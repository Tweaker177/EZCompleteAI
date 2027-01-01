// BRSlotChatBar.m
// EZCompleteUI
//
// Purpose:
//   The lounge chat used inside every slot machine and at every blackjack
//   table. It shows the newest message as a one-line bar and expands into the
//   full conversation (history, composer, profile, winners). The room id
//   decides which conversation it joins.
//
// Changes (blackjack tables):
//   - Rooms whose id starts with "bj:" belong to a blackjack table. They never
//     request lounge host turns (the table's dealer, Lucky Lou, is driven by
//     the br-blackjack function) and show Lucky Lou's name and caption instead
//     of the lounge host's.

#import "BRSlotChatBar.h"
#import "BRGameArtStore.h"
#import "helpers.h"
#import "EZAuthManager.h"
#import "EZSupabaseConfig.h"
#import <objc/runtime.h>
#import <CommonCrypto/CommonDigest.h>

// br-slot-social replies are parsed JSON: any field can be NSNull or the
// wrong type, and messaging boolValue/integerValue — or subscripting a
// non-dictionary — to one of those crashes mid-chat. Coerce every read.
static BOOL BRChatBool(id value) { return [value respondsToSelector:@selector(boolValue)] ? [value boolValue] : NO; }
static NSInteger BRChatInteger(id value) { return [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : 0; }
static NSString *BRChatString(id value) { return [value isKindOfClass:NSString.class] ? value : nil; }
// What a person counts as characters: composed sequences (one emoji,
// one accented letter), not UTF-16 units. The comment cap applies to
// the trimmed text that actually posts.
static NSUInteger BRChatComposedCharacterCount(NSString *text) {
    __block NSUInteger count = 0;
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length)
                             options:NSStringEnumerationByComposedCharacterSequences
                          usingBlock:^(NSString *substring, NSRange substringRange,
                                       NSRange enclosingRange, BOOL *stop) {
        count++;
    }];
    return count;
}
static NSNumber *BRChatNumber(id value) { return [value isKindOfClass:NSNumber.class] ? value : @0; }
static NSDictionary *BRChatDictionary(id value) { return [value isKindOfClass:NSDictionary.class] ? value : @{}; }
// Big-win announcements (kind "big_win") arrive as structured fields so
// each reader sees the sentence in their own language; the server body
// is the English fallback for older builds.
static NSString *BRChatWinGameName(NSString *feature) {
    static NSDictionary<NSString *, NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ names = @{
        @"brainrot_slots": @"Brainrot Classic",
        @"brainrot_penny_slots": @"Penny Pit",
        @"brainrot_plunder_slots": @"Plunder Bay",
        @"brainrot_diamond_slots": @"Diamond Deep",
        @"brainrot_golden_mandarin_slots": @"Golden Mandarin",
        @"brainrot_lucky_gat_slots": @"Lucky Gat",
        @"brainrot_phoenix_pavilion_slots": @"Phoenix Pavilion",
        @"brainrot_penguin_parade_slots": @"Penguin Parade",
        @"brainrot_starlight_odyssey_slots": @"Starlight Odyssey",
        @"brainrot_nitro_rally_slots": @"Nitro Rally",
        @"brainrot_midnight_foundry_slots": @"Midnight Foundry",
        @"brainrot_safari_slots": @"Wild Safari",
        @"brainrot_blackjack": @"Blackjack",
        @"brainrot_roulette": @"Roulette",
    }; });
    return names[feature] ?: feature;
}
static NSString *BRChatBigWinText(NSDictionary *message) {
    NSString *name = BRChatString(message[@"display_name"]) ?: NSLocalizedString(@"BRSlot.Lounge.PlayerFallback", nil);
    NSNumberFormatter *formatter = [NSNumberFormatter new];
    formatter.numberStyle = NSNumberFormatterDecimalStyle;
    NSString *amount = [formatter stringFromNumber:@(BRChatInteger(message[@"win_amount"]))] ?: @"0";
    NSString *game = BRChatWinGameName(BRChatString(message[@"win_game"]) ?: @"");
    return [NSString stringWithFormat:NSLocalizedString(@"BRSlotChatBar.BigWinAnnouncement", nil), name, amount, game];
}
// Profile likes + power packs (tracker #60): the pack price in coins,
// mirrored in br-slot-social as LIKE_PACK_PRICE_COINS. The server is what
// charges — this only labels the buy button — so changing the price is a
// one-line edit in each place.
static const NSInteger BRChatLikePackPriceCoins = 25;
// "1h 5m" / "42m" for pack expiries and the like cooldown.
static NSString *BRChatDurationText(NSTimeInterval seconds) {
    NSInteger minutes = (NSInteger)ceil(MAX(seconds, 0) / 60.0);
    if (minutes >= 60) return [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Lounge.LikesHoursMinutes", nil), @(minutes / 60), @(minutes % 60)];
    return [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Lounge.LikesMinutes", nil), @(MAX(minutes, 1))];
}
static NSDate *BRChatDateFromISO8601(id value) {
    NSString *text = BRChatString(value);
    if (!text.length) return nil;
    NSISO8601DateFormatter *formatter = [NSISO8601DateFormatter new];
    formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
    NSDate *date = [formatter dateFromString:text];
    if (!date) { formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime; date = [formatter dateFromString:text]; }
    return date;
}
// Bundled power-pack art (like_thumb / like_heart): a real image from the
// asset catalog when one exists, otherwise the packaged .b64 copy
// decoded on first use — the same pattern as the Plunder symbols.
static UIImage *BRChatBundledArtImage(NSString *name) {
    static NSMutableDictionary<NSString *, UIImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    if (cache[name]) return cache[name];
    UIImage *image = [UIImage imageNamed:name];
    if (!image) {
        image = [BRGameArtStore imageNamed:name];
    }
    if (image) cache[name] = image;
    return image;
}
// Avatars show at up to 76pt: cap the upload at 512px so a full-resolution
// library photo doesn't become a multi-MB base64 JSON body that times out
// and silently fails the save (same shape as the 1600px ID-upload cap).
static UIImage *BRChatScaledAvatar(UIImage *image) {
    if (!image) return nil;
    CGFloat maxDim = MAX(image.size.width, image.size.height);
    if (maxDim < 1 || maxDim <= 512) return image;
    CGFloat scale = 512.0 / maxDim;
    CGSize size = CGSizeMake(image.size.width * scale, image.size.height * scale);
    UIGraphicsImageRendererFormat *format = [[UIGraphicsImageRendererFormat alloc] init];
    format.scale = 1.0;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull ctx) { [image drawInRect:CGRectMake(0, 0, size.width, size.height)]; }];
}

NSNotificationName const BRSlotProfileDidUpdateNotification = @"BRSlotProfileDidUpdateNotification";
NSNotificationName const BRSlotSoundSettingChangedNotification = @"BRSlotSoundSettingChangedNotification";

static NSString * const BRSlotSoundEnabledKey = @"BRSlotSoundEnabled";
BOOL BRSlotSoundEnabled(void) {
    NSNumber *value = [[NSUserDefaults standardUserDefaults] objectForKey:BRSlotSoundEnabledKey];
    return value ? value.boolValue : YES;
}
void BRSlotSetSoundEnabled(BOOL enabled) {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:BRSlotSoundEnabledKey];
    [[NSNotificationCenter defaultCenter] postNotificationName:BRSlotSoundSettingChangedNotification object:nil];
}

// Displayed avatars are small (76pt board rows, a ~40pt nav button, a 76pt
// editor preview): decode downloads straight to a cover thumbnail at the
// display size instead of keeping the 512px upload alive per row.
static UIImage *BRChatThumbnailFromData(NSData *data, CGFloat points) {
    UIImage *image = data ? [UIImage imageWithData:data] : nil;
    if (!image) return nil;
    if (points < 1) points = 68;
    // Target size in POINTS, rendered at the screen's scale, so the
    // returned image reports the requested point size. (This used to
    // compute the size in pixels with a 1.0 format scale: a 36pt
    // thumbnail came back as a ~108pt image. Fixed-size image views
    // cropped it and looked fine, but the slot picker's profile
    // button sizes itself from the image and ballooned into a big
    // filled slab instead of a photo.)
    CGFloat factor = MAX(points / image.size.width, points / image.size.height);
    CGSize size = CGSizeMake(MAX(1, round(image.size.width * factor)), MAX(1, round(image.size.height * factor)));
    UIGraphicsImageRendererFormat *format = [[UIGraphicsImageRendererFormat alloc] init];
    format.scale = UIScreen.mainScreen.scale;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull ctx) { [image drawInRect:CGRectMake(0, 0, size.width, size.height)]; }];
}
static NSString *BRChatAvatarIdentity(NSString *url) { return url ? ([url componentsSeparatedByString:@"?"].firstObject ?: url) : nil; }
static NSCache<NSString *, UIImage *> *BRChatAvatarCache(void) { static NSCache *cache; static dispatch_once_t once; dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 64; cache.totalCostLimit = 8 * 1024 * 1024; }); return cache; }
static NSUInteger BRChatImageCost(UIImage *image) { return (NSUInteger)(image.size.width * image.scale * image.size.height * image.scale * 4); }
// Cache keys use the avatar identity (URL without its query string):
// signed URLs change between room_state polls, and keying on the full
// URL made every poll a cache miss, so lounge cells flashed the trophy
// placeholder and re-downloaded the same face while scrolling.
static NSString *BRChatAvatarCacheKey(NSString *url, CGFloat points) { return [NSString stringWithFormat:@"%@|%.0f", BRChatAvatarIdentity(url) ?: @"", points]; }

// Avatars are also cached on disk (Library/Caches/BRChatAvatars), keyed by
// the same URL|points string as the memory cache, so the leaderboard shows
// real photos on a cold start instead of the gold placeholder while every
// avatar re-downloads. Caches is not backed up and the system may purge it;
// a miss just downloads again. A changed photo gets a new URL, so a stale
// file can never serve the wrong face.
static NSString *BRChatAvatarDiskPathForKey(NSString *key) {
    static NSString *dir;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
        dir = [caches stringByAppendingPathComponent:@"BRChatAvatars"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    });
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    NSData *keyData = [key dataUsingEncoding:NSUTF8StringEncoding];
    CC_SHA256(keyData.bytes, (CC_LONG)keyData.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int j = 0; j < CC_SHA256_DIGEST_LENGTH; j++) [hex appendFormat:@"%02x", digest[j]];
    return [dir stringByAppendingPathComponent:[hex stringByAppendingString:@".jpg"]];
}

// Synchronous memory/disk lookup so a cell can show the real avatar in
// the same pass that configures it, never flashing the placeholder.
static UIImage *BRChatCachedAvatar(NSString *url, CGFloat points) {
    if (!url.length) return nil;
    NSString *key = BRChatAvatarCacheKey(url, points);
    UIImage *cached = [BRChatAvatarCache() objectForKey:key];
    if (cached) return cached;
    NSData *diskData = [NSData dataWithContentsOfFile:BRChatAvatarDiskPathForKey(key)];
    UIImage *diskImage = diskData.length ? [UIImage imageWithData:diskData] : nil;
    if (diskImage) [BRChatAvatarCache() setObject:diskImage forKey:key cost:BRChatImageCost(diskImage)];
    return diskImage;
}

@interface BRSlotChatPromptController : UIViewController <UITextFieldDelegate, UITextViewDelegate>
@property (nonatomic, copy) NSString *promptTitle, *promptBody, *initialText;
@property (nonatomic, strong) UIImage *avatarImage;
@property (nonatomic, copy) NSString *avatarURLString;
@property (nonatomic, copy) NSArray<NSString *> *actions;
@property (nonatomic, copy) void (^selection)(NSInteger action, NSString *text);
@property (nonatomic, copy) NSString *initialStatus;
@property (nonatomic, copy) void (^selectionWithStatus)(NSInteger action, NSString *text, NSString *status);
@property (nonatomic, strong) UITextView *statusView;
@property (nonatomic, strong) UILabel *statusPlaceholderLabel;
@property (nonatomic, strong) UILabel *statusCountLabel;
@property (nonatomic, strong) UITextField *textField;
@property (nonatomic, strong) UIView *cardView;
@property (nonatomic, strong) NSLayoutConstraint *cardCenterYConstraint;
@property (nonatomic) CGRect keyboardFrame;
@end

@implementation BRSlotChatPromptController
- (void)viewDidLoad { [super viewDidLoad]; self.view.backgroundColor = [UIColor colorWithRed:.055 green:.02 blue:.12 alpha:1]; self.modalPresentationStyle = UIModalPresentationPageSheet; self.sheetPresentationController.detents = @[[UISheetPresentationControllerDetent mediumDetent]]; self.sheetPresentationController.prefersGrabberVisible = YES; self.sheetPresentationController.preferredCornerRadius = 25;
    UIView *card = [UIView new]; card.backgroundColor = [UIColor colorWithRed:.13 green:.045 blue:.23 alpha:1]; card.layer.cornerRadius = 22; card.layer.borderWidth = 1; card.layer.borderColor = [UIColor colorWithRed:1 green:.75 blue:.18 alpha:.62].CGColor; card.translatesAutoresizingMaskIntoConstraints = NO; [self.view addSubview:card]; self.cardView = card; UITapGestureRecognizer *bgTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(br_backgroundTapped:)]; bgTap.cancelsTouchesInView = NO; [self.view addGestureRecognizer:bgTap];
    UILabel *title = [UILabel new]; title.text = self.promptTitle; title.textColor = UIColor.whiteColor; title.font = [UIFont systemFontOfSize:24 weight:UIFontWeightBlack]; title.numberOfLines = 2; title.translatesAutoresizingMaskIntoConstraints = NO; [card addSubview:title];
    UILabel *body = [UILabel new]; body.text = self.promptBody; body.textColor = [UIColor colorWithWhite:.73 alpha:1]; body.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium]; body.numberOfLines = 0; body.translatesAutoresizingMaskIntoConstraints = NO; [card addSubview:body];
    UIImageView *avatarView = nil;
    if (self.avatarImage || self.avatarURLString.length) { avatarView = [UIImageView new]; avatarView.image = self.avatarImage ?: [UIImage systemImageNamed:@"person.crop.circle.fill"]; avatarView.tintColor = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1]; avatarView.contentMode = UIViewContentModeScaleAspectFill; avatarView.clipsToBounds = YES; avatarView.layer.cornerRadius = 38; avatarView.layer.borderWidth = 1; avatarView.layer.borderColor = [UIColor colorWithRed:1 green:.75 blue:.18 alpha:.62].CGColor; avatarView.backgroundColor = [UIColor colorWithWhite:1 alpha:.07]; avatarView.translatesAutoresizingMaskIntoConstraints = NO; [card addSubview:avatarView]; if (!self.avatarImage && self.avatarURLString.length) { __weak UIImageView *weakAvatar = avatarView; [BRSlotChatBar loadAvatarThumbnailForURL:self.avatarURLString points:76 completion:^(UIImage *image) { if (image) weakAvatar.image = image; }]; } }
    self.textField = [UITextField new]; self.textField.text = self.initialText; self.textField.placeholder = NSLocalizedString(@"BRSlot.Lounge.DisplayName", nil); self.textField.textColor = UIColor.whiteColor; self.textField.backgroundColor = [UIColor colorWithWhite:1 alpha:.09]; self.textField.layer.cornerRadius = 12; self.textField.leftView = [[UIView alloc] initWithFrame:CGRectMake(0,0,12,1)]; self.textField.leftViewMode = UITextFieldViewModeAlways; self.textField.translatesAutoresizingMaskIntoConstraints = NO; [card addSubview:self.textField]; self.textField.hidden = !self.initialText; self.textField.delegate = self; self.textField.returnKeyType = UIReturnKeyDone; EZInstallKeyboardDoneBar(self.textField);
    if (self.initialStatus) {
        self.statusView = [UITextView new]; self.statusView.text = self.initialStatus; self.statusView.font = [UIFont systemFontOfSize:15]; self.statusView.textColor = UIColor.whiteColor; self.statusView.backgroundColor = [UIColor colorWithWhite:1 alpha:.09]; self.statusView.layer.cornerRadius = 12; self.statusView.textContainerInset = UIEdgeInsetsMake(10, 8, 10, 8); self.statusView.translatesAutoresizingMaskIntoConstraints = NO; self.statusView.delegate = self; EZInstallKeyboardDoneBar(self.statusView); [card addSubview:self.statusView];
        self.statusPlaceholderLabel = [UILabel new]; self.statusPlaceholderLabel.text = NSLocalizedString(@"BRSlotChatBar.AddAStatusU2026", nil); self.statusPlaceholderLabel.font = [UIFont systemFontOfSize:15]; self.statusPlaceholderLabel.textColor = [UIColor colorWithWhite:.55 alpha:1]; self.statusPlaceholderLabel.translatesAutoresizingMaskIntoConstraints = NO; self.statusPlaceholderLabel.hidden = self.initialStatus.length > 0; [card addSubview:self.statusPlaceholderLabel];
        self.statusCountLabel = [UILabel new]; self.statusCountLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium]; self.statusCountLabel.textColor = [UIColor colorWithWhite:.55 alpha:1]; self.statusCountLabel.textAlignment = NSTextAlignmentRight; self.statusCountLabel.translatesAutoresizingMaskIntoConstraints = NO; [card addSubview:self.statusCountLabel];
        [self updateStatusCount];
    }
    UIStackView *buttons = [UIStackView new]; buttons.axis = UILayoutConstraintAxisVertical; buttons.spacing = 9; buttons.translatesAutoresizingMaskIntoConstraints = NO; [card addSubview:buttons]; [self.actions enumerateObjectsUsingBlock:^(NSString *name, NSUInteger index, BOOL *stop) { UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem]; [b setTitle:name forState:UIControlStateNormal]; [b setTitleColor:index == self.actions.count - 1 ? [UIColor colorWithWhite:.72 alpha:1] : UIColor.whiteColor forState:UIControlStateNormal]; b.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBlack]; b.backgroundColor = index == self.actions.count - 1 ? [UIColor colorWithWhite:1 alpha:.07] : [UIColor colorWithRed:.58 green:.12 blue:.42 alpha:1]; b.layer.cornerRadius = 12; b.tag = index; [b addTarget:self action:@selector(tapped:) forControlEvents:UIControlEventTouchUpInside]; [buttons addArrangedSubview:b]; [b.heightAnchor constraintEqualToConstant:43].active = YES; }];
    NSLayoutYAxisAnchor *buttonsTop = self.statusCountLabel ? self.statusCountLabel.bottomAnchor : (self.textField.hidden ? (avatarView ? avatarView.bottomAnchor : body.bottomAnchor) : self.textField.bottomAnchor); CGFloat buttonsGap = self.statusCountLabel ? 14 : 18;
    self.cardCenterYConstraint = [card.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor]; [NSLayoutConstraint activateConstraints:@[[card.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:18], [card.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-18], self.cardCenterYConstraint, [title.topAnchor constraintEqualToAnchor:card.topAnchor constant:22], [title.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20], [title.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20], [body.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:7], [body.leadingAnchor constraintEqualToAnchor:title.leadingAnchor], [body.trailingAnchor constraintEqualToAnchor:title.trailingAnchor], [self.textField.topAnchor constraintEqualToAnchor:avatarView ? avatarView.bottomAnchor : body.bottomAnchor constant:avatarView ? 14 : 16], [self.textField.leadingAnchor constraintEqualToAnchor:title.leadingAnchor], [self.textField.trailingAnchor constraintEqualToAnchor:title.trailingAnchor], [self.textField.heightAnchor constraintEqualToConstant:46], [buttons.topAnchor constraintEqualToAnchor:buttonsTop constant:buttonsGap], [buttons.leadingAnchor constraintEqualToAnchor:title.leadingAnchor], [buttons.trailingAnchor constraintEqualToAnchor:title.trailingAnchor], [buttons.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-20]]]; if (self.statusView) [NSLayoutConstraint activateConstraints:@[[self.statusView.topAnchor constraintEqualToAnchor:self.textField.bottomAnchor constant:10], [self.statusView.leadingAnchor constraintEqualToAnchor:title.leadingAnchor], [self.statusView.trailingAnchor constraintEqualToAnchor:title.trailingAnchor], [self.statusView.heightAnchor constraintEqualToConstant:66], [self.statusPlaceholderLabel.topAnchor constraintEqualToAnchor:self.statusView.topAnchor constant:10], [self.statusPlaceholderLabel.leadingAnchor constraintEqualToAnchor:self.statusView.leadingAnchor constant:13], [self.statusCountLabel.topAnchor constraintEqualToAnchor:self.statusView.bottomAnchor constant:5], [self.statusCountLabel.leadingAnchor constraintEqualToAnchor:title.leadingAnchor], [self.statusCountLabel.trailingAnchor constraintEqualToAnchor:title.trailingAnchor]]]; if (avatarView) [NSLayoutConstraint activateConstraints:@[[avatarView.topAnchor constraintEqualToAnchor:body.bottomAnchor constant:14], [avatarView.centerXAnchor constraintEqualToAnchor:card.centerXAnchor], [avatarView.widthAnchor constraintEqualToConstant:76], [avatarView.heightAnchor constraintEqualToConstant:76]]]; }
- (void)tapped:(UIButton *)sender { NSString *text = self.textField.text ?: @""; NSString *status = self.statusView ? (self.statusView.text ?: @"") : nil; NSInteger action = sender.tag; [self dismissViewControllerAnimated:YES completion:^{ if (self.selectionWithStatus) self.selectionWithStatus(action, text, status); else if (self.selection) self.selection(action, text); }]; }
- (void)updateStatusCount { self.statusCountLabel.text = [NSString stringWithFormat:@"%lu / 280", (unsigned long)self.statusView.text.length]; self.statusPlaceholderLabel.hidden = self.statusView.text.length > 0; }
- (void)textViewDidChange:(UITextView *)textView { [self updateStatusCount]; }
- (BOOL)textView:(UITextView *)textView shouldChangeTextInRange:(NSRange)range replacementText:(NSString *)text { NSString *next = [textView.text stringByReplacingCharactersInRange:range withString:text]; return next.length <= 280; }
// Keyboard handling: the card is centered in a medium sheet and the
// action buttons sit at its bottom, so an open keyboard covers them
// and the name cannot be saved. While the keyboard is up, shift the
// card up — but cap the shift so the card's top never leaves the safe
// area. The profile editor's card is taller than the space above the
// keyboard, and the old full-overlap shift pushed the name and status
// fields off the top of the sheet, so typing there was blind. When
// the whole card cannot fit, shift only far enough to keep the field
// being edited above the keyboard; switching fields while the
// keyboard is up re-adjusts. Done or a tap outside the card dismisses
// the keyboard and the card settles back.
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(br_keyboardWillShow:) name:UIKeyboardWillShowNotification object:nil]; [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(br_keyboardWillHide:) name:UIKeyboardWillHideNotification object:nil]; }
- (void)viewWillDisappear:(BOOL)animated { [super viewWillDisappear:animated]; [[NSNotificationCenter defaultCenter] removeObserver:self name:UIKeyboardWillShowNotification object:nil]; [[NSNotificationCenter defaultCenter] removeObserver:self name:UIKeyboardWillHideNotification object:nil]; }
- (void)br_keyboardWillShow:(NSNotification *)note { if (self.textField.hidden) return; self.keyboardFrame = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue]; [self br_adjustCardForKeyboardWithNote:note]; }
- (void)br_adjustCardForKeyboardWithNote:(NSNotification *)note {
    self.cardCenterYConstraint.constant = 0;
    [self.view layoutIfNeeded];
    CGRect kb = [self.view convertRect:self.keyboardFrame fromView:nil];
    // The Done bar sits above the reported keyboard frame.
    CGFloat kbTop = CGRectGetMinY(kb) - EZKeyboardAccessoryHeight(self.view);
    CGFloat safeTop = self.view.safeAreaInsets.top + 8;
    CGFloat topLimit = CGRectGetMinY(self.cardView.frame) - safeTop;
    if (topLimit < 0) topLimit = 0;
    CGFloat shift;
    if (CGRectGetHeight(self.cardView.frame) <= kbTop - safeTop) {
        // The whole card fits above the keyboard: shift by the full
        // overlap so the action buttons stay reachable too.
        shift = CGRectGetMaxY(self.cardView.frame) - kbTop + 16;
    } else {
        // Only the field being edited can be guaranteed visible.
        UIView *field = self.statusView.isFirstResponder ? (UIView *)self.statusView : (UIView *)self.textField;
        CGFloat fieldBottom = CGRectGetMaxY([field convertRect:field.bounds toView:self.view]);
        shift = fieldBottom - (kbTop - 8);
        if (shift > topLimit) shift = topLimit;
    }
    if (shift <= 0) return;
    self.cardCenterYConstraint.constant = -shift;
    NSTimeInterval duration = note ? [note.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue] : 0.25;
    UIViewAnimationOptions options = note ? (UIViewAnimationOptions)([note.userInfo[UIKeyboardAnimationCurveUserInfoKey] integerValue] << 16) : UIViewAnimationOptionCurveEaseInOut;
    [UIView animateWithDuration:duration delay:0 options:options animations:^{ [self.view layoutIfNeeded]; } completion:nil];
}
- (void)textFieldDidBeginEditing:(UITextField *)textField { if (!CGRectIsEmpty(self.keyboardFrame)) [self br_adjustCardForKeyboardWithNote:nil]; }
- (void)textViewDidBeginEditing:(UITextView *)textView { if (!CGRectIsEmpty(self.keyboardFrame)) [self br_adjustCardForKeyboardWithNote:nil]; }
- (void)br_keyboardWillHide:(NSNotification *)note { self.keyboardFrame = CGRectZero; if (self.cardCenterYConstraint.constant == 0) return; self.cardCenterYConstraint.constant = 0; [UIView animateWithDuration:[note.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue] delay:0 options:([note.userInfo[UIKeyboardAnimationCurveUserInfoKey] integerValue] << 16) animations:^{ [self.view layoutIfNeeded]; } completion:nil]; }
- (BOOL)textFieldShouldReturn:(UITextField *)textField { [textField resignFirstResponder]; return YES; }
- (void)br_backgroundTapped:(UITapGestureRecognizer *)tap { if (!CGRectContainsPoint(self.cardView.frame, [tap locationInView:self.view])) { [self.textField resignFirstResponder]; [self.statusView resignFirstResponder]; } }
@end

// Player profile as a page sheet over the game, opened by tapping a
// leaderboard row or a lounge message's avatar: big picture, their
// status, and their numbers for the day and all time. Leaderboard data
// rides on the row itself (br-slot-social enriches every row), so that
// opener needs no extra request; the chat opener fetches the same row
// shape with the player_profile action. Likes are the one exception:
// counts can move while the board sits open, so the profile re-reads like
// state (and pack state, on your own profile) through the chat bar's
// request path.
@interface BRSlotPlayerProfileController : UIViewController <UITextViewDelegate>
@property (nonatomic, copy) NSString *playerName;
@property (nonatomic, copy) NSString *playerID;
@property (nonatomic, copy) NSString *avatarURLString;
@property (nonatomic, strong) UIImage *avatarImage;
@property (nonatomic, copy) NSString *statusText;
@property (nonatomic, copy) NSDictionary *stats;
// Runs a br-slot-social request for the likes actions (like_status,
// like_player, buy_like_pack); set by the chat bar that opened this
// profile. Nil on surfaces that cannot like (button and packs stay away).
@property (nonatomic, copy) void (^likesRequest)(NSDictionary *params, void (^completion)(NSDictionary *json, NSString *error));
@property (nonatomic, strong) UIButton *likeButton;
@property (nonatomic, strong) NSTimer *likeTimer;
@property (nonatomic, strong) UIView *likeContainer;
@property (nonatomic, strong) UILabel *likeCaption;
@property (nonatomic, strong) UILabel *likesReceivedValue;
@property (nonatomic, strong) UILabel *likesGivenValue;
@property (nonatomic, strong) UILabel *chipsValue;
@property (nonatomic, strong) UILabel *givingChargeCount;
@property (nonatomic, strong) UILabel *receivingChargeCount;
@property (nonatomic, strong) UIStackView *likeLogStack;
@property (nonatomic, strong) UIScrollView *profileScrollView;
@property (nonatomic, strong) UIStackView *commentsStack;
@property (nonatomic, strong) UITextView *commentComposer;
@property (nonatomic, strong) UILabel *commentPlaceholder;
@property (nonatomic, strong) UILabel *commentCounter;
@property (nonatomic, strong) UIButton *commentPostButton;
@property (nonatomic, strong) UILabel *commentStatus;
@property (nonatomic, strong) UIView *commentConfirmBox;
@property (nonatomic, strong) UILabel *commentConfirmLabel;
@property (nonatomic, strong) UIButton *commentConfirmButton;
@property (nonatomic, copy) NSString *pendingCommentID;
@property (nonatomic) BOOL pendingCommentIsDelete;
@property (nonatomic) BOOL commentPosting;
@property (nonatomic, strong) UIView *packsCard;
@property (nonatomic, strong) UILabel *givingPackDetail;
@property (nonatomic, strong) UILabel *receivingPackDetail;
@property (nonatomic, strong) UILabel *packMessage;
@property (nonatomic) BOOL isSelfProfile;
@property (nonatomic) NSInteger likeWeight;
@property (nonatomic, copy) NSString *nextLikeAt;
@end
@implementation BRSlotPlayerProfileController
- (NSString *)formattedNumber:(id)value {
    NSNumberFormatter *formatter = [NSNumberFormatter new];
    formatter.numberStyle = NSNumberFormatterDecimalStyle;
    return [formatter stringFromNumber:BRChatNumber(value)] ?: @"0";
}
- (UILabel *)addStatRowToStack:(UIStackView *)stack label:(NSString *)label value:(NSString *)value {
    UIView *row = [UIView new];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    UILabel *name = [UILabel new];
    name.text = label;
    name.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    name.textColor = [UIColor colorWithWhite:.72 alpha:1];
    name.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:name];
    UILabel *amount = [UILabel new];
    amount.text = value;
    amount.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    amount.textColor = UIColor.whiteColor;
    amount.textAlignment = NSTextAlignmentRight;
    amount.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:amount];
    [NSLayoutConstraint activateConstraints:@[
        [name.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [name.topAnchor constraintEqualToAnchor:row.topAnchor constant:7],
        [name.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-7],
        [amount.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [amount.leadingAnchor constraintGreaterThanOrEqualToAnchor:name.trailingAnchor constant:12],
        [amount.centerYAnchor constraintEqualToAnchor:name.centerYAnchor]]];
    [stack addArrangedSubview:row];
    return amount;
}
- (void)addSectionHeaderToStack:(UIStackView *)stack text:(NSString *)text {
    UILabel *header = [UILabel new];
    header.text = text;
    header.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBlack];
    header.textColor = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1];
    [stack addArrangedSubview:header];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:.055 green:.02 blue:.12 alpha:1];
    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];
    self.profileScrollView = scroll;
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(profileKeyboardWillChangeFrame:) name:UIKeyboardWillChangeFrameNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(profileKeyboardWillHide:) name:UIKeyboardWillHideNotification object:nil];
    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14;
    stack.alignment = UIStackViewAlignmentFill;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setImage:[UIImage systemImageNamed:@"xmark.circle.fill"] forState:UIControlStateNormal];
    close.tintColor = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1];
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [close addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:close];
    UIImageView *avatar = [UIImageView new];
    avatar.image = [UIImage systemImageNamed:@"person.crop.circle.fill"];
    avatar.tintColor = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1];
    avatar.contentMode = UIViewContentModeScaleAspectFill;
    avatar.clipsToBounds = YES;
    avatar.layer.cornerRadius = 28;
    avatar.layer.borderWidth = 1;
    avatar.layer.borderColor = [UIColor colorWithRed:1 green:.75 blue:.18 alpha:.62].CGColor;
    avatar.backgroundColor = [UIColor colorWithWhite:1 alpha:.07];
    avatar.translatesAutoresizingMaskIntoConstraints = NO;
    [avatar.heightAnchor constraintEqualToConstant:280].active = YES;
    [stack addArrangedSubview:avatar];
    // Open with the real photo when the opener already has it preloaded
    // (the leaderboard does); the full-size load below then only sharpens
    // it — the placeholder glyph never shows for that player.
    if (self.avatarImage) { avatar.image = self.avatarImage; avatar.tintColor = nil; }
    if (self.avatarURLString.length) {
        __weak UIImageView *weakAvatar = avatar;
        [BRSlotChatBar loadAvatarThumbnailForURL:self.avatarURLString points:280 completion:^(UIImage *image) { if (image) { weakAvatar.image = image; weakAvatar.tintColor = nil; } }];
    }
    UILabel *name = [UILabel new];
    name.text = self.playerName;
    name.font = [UIFont systemFontOfSize:26 weight:UIFontWeightBlack];
    name.textColor = UIColor.whiteColor;
    name.textAlignment = NSTextAlignmentCenter;
    name.numberOfLines = 0;
    [stack addArrangedSubview:name];
    NSString *status = [self.statusText stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (status.length) {
        UILabel *statusLabel = [UILabel new];
        statusLabel.text = status;
        statusLabel.font = [UIFont systemFontOfSize:16];
        statusLabel.textColor = [UIColor colorWithWhite:.88 alpha:1];
        statusLabel.textAlignment = NSTextAlignmentCenter;
        statusLabel.numberOfLines = 0;
        [stack addArrangedSubview:statusLabel];
    }
    // Like button: a round thumbs-up, not a banner button. Hourly per
    // pair, enforced server-side. Its state comes from like_status (see
    // refreshLikeStatus); until that lands it shows ready, and a tap the
    // server refuses for cooldown still returns the reopen time, which
    // the caption under the thumb displays.
    if (self.playerID.length && self.likesRequest) {
        UIView *likeWrap = [UIView new];
        likeWrap.translatesAutoresizingMaskIntoConstraints = NO;
        UIButton *like = [UIButton buttonWithType:UIButtonTypeCustom];
        like.translatesAutoresizingMaskIntoConstraints = NO;
        UIImageSymbolConfiguration *thumbConfig = [UIImageSymbolConfiguration configurationWithPointSize:29 weight:UIImageSymbolWeightSemibold];
        [like setImage:[[UIImage systemImageNamed:@"hand.thumbsup.fill" withConfiguration:thumbConfig] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] forState:UIControlStateNormal];
        like.layer.cornerRadius = 32;
        [like addTarget:self action:@selector(likeTapped) forControlEvents:UIControlEventTouchUpInside];
        like.accessibilityLabel = NSLocalizedString(@"BRSlot.Lounge.LikeButton", nil);
        [likeWrap addSubview:like];
        UILabel *caption = [UILabel new];
        caption.translatesAutoresizingMaskIntoConstraints = NO;
        caption.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        caption.textAlignment = NSTextAlignmentCenter;
        [likeWrap addSubview:caption];
        [NSLayoutConstraint activateConstraints:@[
            [like.topAnchor constraintEqualToAnchor:likeWrap.topAnchor],
            [like.centerXAnchor constraintEqualToAnchor:likeWrap.centerXAnchor],
            [like.widthAnchor constraintEqualToConstant:64],
            [like.heightAnchor constraintEqualToConstant:64],
            [caption.topAnchor constraintEqualToAnchor:like.bottomAnchor constant:5],
            [caption.leadingAnchor constraintEqualToAnchor:likeWrap.leadingAnchor],
            [caption.trailingAnchor constraintEqualToAnchor:likeWrap.trailingAnchor],
            [caption.bottomAnchor constraintEqualToAnchor:likeWrap.bottomAnchor],
        ]];
        self.likeButton = like;
        self.likeCaption = caption;
        self.likeContainer = likeWrap;
        [stack addArrangedSubview:likeWrap];
        [self refreshLikeButton];
    }
    UIView *card = [UIView new];
    card.backgroundColor = [UIColor colorWithRed:.13 green:.045 blue:.23 alpha:1];
    card.layer.cornerRadius = 18;
    card.layer.borderWidth = 1;
    card.layer.borderColor = [UIColor colorWithRed:1 green:.75 blue:.18 alpha:.4].CGColor;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    UIStackView *statsStack = [UIStackView new];
    statsStack.axis = UILayoutConstraintAxisVertical;
    statsStack.spacing = 2;
    statsStack.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:statsStack];
    [NSLayoutConstraint activateConstraints:@[
        [statsStack.topAnchor constraintEqualToAnchor:card.topAnchor constant:14],
        [statsStack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14],
        [statsStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [statsStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18]]];
    [self addSectionHeaderToStack:statsStack text:NSLocalizedString(@"BRSlotChatBar.Today", nil)];
    [self addStatRowToStack:statsStack label:NSLocalizedString(@"BRSlotChatBar.Won", nil) value:[self formattedNumber:self.stats[@"won_24h"]]];
    [self addStatRowToStack:statsStack label:NSLocalizedString(@"BRSlotChatBar.BestHit", nil) value:[self formattedNumber:self.stats[@"best_24h"]]];
    [self addSectionHeaderToStack:statsStack text:NSLocalizedString(@"BRSlotChatBar.AllTime", nil)];
    [self addStatRowToStack:statsStack label:NSLocalizedString(@"BRSlotChatBar.Winnings", nil) value:[self formattedNumber:self.stats[@"won_all"]]];
    [self addStatRowToStack:statsStack label:NSLocalizedString(@"BRSlotChatBar.BiggestWin", nil) value:[self formattedNumber:self.stats[@"best_all"]]];
    [self addStatRowToStack:statsStack label:NSLocalizedString(@"BRSlotChatBar.TotalSpins", nil) value:[self formattedNumber:self.stats[@"spins_all"]]];
    [self addStatRowToStack:statsStack label:NSLocalizedString(@"BRSlotChatBar.RecordedWins", nil) value:[self formattedNumber:self.stats[@"wins_all"]]];
    NSString *favorite = BRChatString(self.stats[@"favorite_game"]);
    [self addStatRowToStack:statsStack label:NSLocalizedString(@"BRSlotChatBar.FavoriteSlot", nil) value:favorite.length ? favorite : @"—"];
    // Blackjack record, shown once the player has played a hand.
    if ([self.stats[@"bj_hands"] respondsToSelector:@selector(integerValue)] && [self.stats[@"bj_hands"] integerValue] > 0) {
        [self addSectionHeaderToStack:statsStack text:NSLocalizedString(@"BRSlotChatBar.Blackjack", nil)];
        [self addStatRowToStack:statsStack label:NSLocalizedString(@"BRSlotChatBar.HandsPlayed", nil) value:[self formattedNumber:self.stats[@"bj_hands"]]];
        [self addStatRowToStack:statsStack label:NSLocalizedString(@"BRSlotChatBar.HandsWon", nil) value:[self formattedNumber:self.stats[@"bj_won"]]];
        [self addStatRowToStack:statsStack label:NSLocalizedString(@"BRSlotChatBar.BiggestWin", nil) value:[self formattedNumber:self.stats[@"bj_best"]]];
        [self addStatRowToStack:statsStack label:NSLocalizedString(@"BRSlotChatBar.Blackjacks", nil) value:[self formattedNumber:self.stats[@"bj_blackjacks"]]];
        [self addStatRowToStack:statsStack label:NSLocalizedString(@"BRSlotChatBar.CoinsWon", nil) value:[self formattedNumber:self.stats[@"bj_total_won"]]];
    }
    // Roulette record, shown once the player has bet a round.
    if ([self.stats[@"rl_spins"] respondsToSelector:@selector(integerValue)] && [self.stats[@"rl_spins"] integerValue] > 0) {
        [self addSectionHeaderToStack:statsStack text:NSLocalizedString(@"BRSlotChatBar.Roulette", nil)];
        [self addStatRowToStack:statsStack label:NSLocalizedString(@"BRSlotChatBar.Spins", nil) value:[self formattedNumber:self.stats[@"rl_spins"]]];
        [self addStatRowToStack:statsStack label:NSLocalizedString(@"BRSlotChatBar.RoundsWon", nil) value:[self formattedNumber:self.stats[@"rl_wins"]]];
        [self addStatRowToStack:statsStack label:NSLocalizedString(@"BRSlotChatBar.BiggestWin", nil) value:[self formattedNumber:self.stats[@"rl_best"]]];
    }
    [stack addArrangedSubview:card];
    // Likes card: likes received (the headline number), likes given,
    // chips, and the two charge levels — the ×N a like from or to this
    // player carries from their active packs.
    UIView *likesCard = [UIView new];
    likesCard.backgroundColor = [UIColor colorWithRed:.13 green:.045 blue:.23 alpha:1];
    likesCard.layer.cornerRadius = 18;
    likesCard.layer.borderWidth = 1;
    likesCard.layer.borderColor = [UIColor colorWithRed:1 green:.75 blue:.18 alpha:.4].CGColor;
    likesCard.translatesAutoresizingMaskIntoConstraints = NO;
    UIStackView *likesStack = [UIStackView new];
    likesStack.axis = UILayoutConstraintAxisVertical;
    likesStack.spacing = 2;
    likesStack.translatesAutoresizingMaskIntoConstraints = NO;
    [likesCard addSubview:likesStack];
    [NSLayoutConstraint activateConstraints:@[
        [likesStack.topAnchor constraintEqualToAnchor:likesCard.topAnchor constant:14],
        [likesStack.bottomAnchor constraintEqualToAnchor:likesCard.bottomAnchor constant:-14],
        [likesStack.leadingAnchor constraintEqualToAnchor:likesCard.leadingAnchor constant:18],
        [likesStack.trailingAnchor constraintEqualToAnchor:likesCard.trailingAnchor constant:-18]]];
    [self addSectionHeaderToStack:likesStack text:NSLocalizedString(@"BRSlot.Lounge.LikesSection", nil)];
    self.likesReceivedValue = [self addStatRowToStack:likesStack label:NSLocalizedString(@"BRSlot.Lounge.LikesReceived", nil) value:[self formattedNumber:self.stats[@"likes_received"]]];
    self.likesGivenValue = [self addStatRowToStack:likesStack label:NSLocalizedString(@"BRSlot.Lounge.LikesGiven", nil) value:[self formattedNumber:self.stats[@"likes_given"]]];
    self.chipsValue = [self addStatRowToStack:likesStack label:NSLocalizedString(@"BRSlot.Lounge.LikesChips", nil) value:[self formattedNumber:self.stats[@"coins_balance"]]];
    // Charge levels as artwork + pack count: thumbs-up × giving packs,
    // heart × receiving packs.
    UIStackView *chargeRow = [[UIStackView alloc] init];
    chargeRow.axis = UILayoutConstraintAxisHorizontal;
    chargeRow.alignment = UIStackViewAlignmentCenter;
    chargeRow.spacing = 8;
    chargeRow.translatesAutoresizingMaskIntoConstraints = NO;
    // On another player's profile each side is tappable and gifts that
    // flavor of pack to them; on your own profile the taps do nothing
    // (self-purchase lives in the POWER PACKS card).
    UIStackView *givingSide = [[UIStackView alloc] init];
    givingSide.axis = UILayoutConstraintAxisHorizontal;
    givingSide.alignment = UIStackViewAlignmentCenter;
    givingSide.spacing = 8;
    [givingSide addArrangedSubview:[self chargeIconViewForArt:@"like_thumb" symbol:@"hand.thumbsup.fill" tint:[UIColor colorWithRed:.25 green:.55 blue:1 alpha:1]]];
    self.givingChargeCount = [self chargeCountLabelWithValue:self.stats[@"packs_giving"]];
    [givingSide addArrangedSubview:self.givingChargeCount];
    givingSide.accessibilityIdentifier = @"giving";
    [givingSide addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(giftPackTapped:)]];
    [chargeRow addArrangedSubview:givingSide];
    UIView *chargeSpacer = [UIView new];
    [chargeSpacer setContentHuggingPriority:1 forAxis:UILayoutConstraintAxisHorizontal];
    [chargeRow addArrangedSubview:chargeSpacer];
    UIStackView *receivingSide = [[UIStackView alloc] init];
    receivingSide.axis = UILayoutConstraintAxisHorizontal;
    receivingSide.alignment = UIStackViewAlignmentCenter;
    receivingSide.spacing = 8;
    [receivingSide addArrangedSubview:[self chargeIconViewForArt:@"like_heart" symbol:@"heart.fill" tint:[UIColor colorWithRed:1 green:.3 blue:.45 alpha:1]]];
    self.receivingChargeCount = [self chargeCountLabelWithValue:self.stats[@"packs_receiving"]];
    [receivingSide addArrangedSubview:self.receivingChargeCount];
    receivingSide.accessibilityIdentifier = @"receiving";
    [receivingSide addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(giftPackTapped:)]];
    [chargeRow addArrangedSubview:receivingSide];
    [likesStack addArrangedSubview:chargeRow];
    [stack addArrangedSubview:likesCard];
    // Like log card: the most recent likes this player received, newest
    // first. Rows arrive with like_status (recent_likes) and render via
    // renderLikeLog:; until that lands the card is just its header.
    UIView *logCard = [UIView new];
    logCard.backgroundColor = [UIColor colorWithRed:.13 green:.045 blue:.23 alpha:1];
    logCard.layer.cornerRadius = 18;
    logCard.layer.borderWidth = 1;
    logCard.layer.borderColor = [UIColor colorWithRed:1 green:.75 blue:.18 alpha:.4].CGColor;
    logCard.translatesAutoresizingMaskIntoConstraints = NO;
    UIStackView *logStack = [UIStackView new];
    logStack.axis = UILayoutConstraintAxisVertical;
    logStack.spacing = 6;
    logStack.translatesAutoresizingMaskIntoConstraints = NO;
    [logCard addSubview:logStack];
    [NSLayoutConstraint activateConstraints:@[
        [logStack.topAnchor constraintEqualToAnchor:logCard.topAnchor constant:14],
        [logStack.bottomAnchor constraintEqualToAnchor:logCard.bottomAnchor constant:-14],
        [logStack.leadingAnchor constraintEqualToAnchor:logCard.leadingAnchor constant:18],
        [logStack.trailingAnchor constraintEqualToAnchor:logCard.trailingAnchor constant:-18]]];
    [self addSectionHeaderToStack:logStack text:NSLocalizedString(@"BRSlot.Lounge.LikeLogSection", nil)];
    self.likeLogStack = logStack;
    [stack addArrangedSubview:logCard];
    // Comment board card, right under the like log: a composer (144
    // characters, the server's limit) over the comments other players
    // left on this profile. Posting on your own board is allowed too,
    // so the composer shows either way; delete and report ride on each
    // row's can_delete / mine flags from the server.
    if (self.playerID.length && self.likesRequest) {
        UIView *commentsCard = [UIView new];
        commentsCard.backgroundColor = [UIColor colorWithRed:.13 green:.045 blue:.23 alpha:1];
        commentsCard.layer.cornerRadius = 18;
        commentsCard.layer.borderWidth = 1;
        commentsCard.layer.borderColor = [UIColor colorWithRed:1 green:.75 blue:.18 alpha:.4].CGColor;
        commentsCard.translatesAutoresizingMaskIntoConstraints = NO;
        UIStackView *commentsInner = [UIStackView new];
        commentsInner.axis = UILayoutConstraintAxisVertical;
        commentsInner.spacing = 10;
        commentsInner.translatesAutoresizingMaskIntoConstraints = NO;
        [commentsCard addSubview:commentsInner];
        [NSLayoutConstraint activateConstraints:@[
            [commentsInner.topAnchor constraintEqualToAnchor:commentsCard.topAnchor constant:14],
            [commentsInner.bottomAnchor constraintEqualToAnchor:commentsCard.bottomAnchor constant:-14],
            [commentsInner.leadingAnchor constraintEqualToAnchor:commentsCard.leadingAnchor constant:18],
            [commentsInner.trailingAnchor constraintEqualToAnchor:commentsCard.trailingAnchor constant:-18]]];
        [self addSectionHeaderToStack:commentsInner text:NSLocalizedString(@"BRSlot.Lounge.CommentsSection", nil)];
        UIView *composerWrap = [UIView new];
        composerWrap.translatesAutoresizingMaskIntoConstraints = NO;
        [composerWrap.heightAnchor constraintEqualToConstant:72].active = YES;
        UITextView *composer = [UITextView new];
        composer.font = [UIFont systemFontOfSize:15];
        composer.textColor = UIColor.whiteColor;
        composer.backgroundColor = [UIColor colorWithWhite:1 alpha:.09];
        composer.layer.cornerRadius = 12;
        composer.textContainerInset = UIEdgeInsetsMake(10, 8, 10, 8);
        composer.translatesAutoresizingMaskIntoConstraints = NO;
        composer.delegate = self;
        composer.accessibilityLabel = NSLocalizedString(@"BRSlot.Lounge.CommentPlaceholder", nil);
        EZInstallKeyboardDoneBar(composer);
        [composerWrap addSubview:composer];
        UILabel *placeholder = [UILabel new];
        placeholder.text = NSLocalizedString(@"BRSlot.Lounge.CommentPlaceholder", nil);
        placeholder.font = [UIFont systemFontOfSize:15];
        placeholder.textColor = [UIColor colorWithWhite:1 alpha:.45];
        placeholder.numberOfLines = 0;
        placeholder.userInteractionEnabled = NO;
        placeholder.translatesAutoresizingMaskIntoConstraints = NO;
        [composerWrap addSubview:placeholder];
        [NSLayoutConstraint activateConstraints:@[
            [composer.topAnchor constraintEqualToAnchor:composerWrap.topAnchor],
            [composer.bottomAnchor constraintEqualToAnchor:composerWrap.bottomAnchor],
            [composer.leadingAnchor constraintEqualToAnchor:composerWrap.leadingAnchor],
            [composer.trailingAnchor constraintEqualToAnchor:composerWrap.trailingAnchor],
            [placeholder.topAnchor constraintEqualToAnchor:composerWrap.topAnchor constant:10],
            [placeholder.leadingAnchor constraintEqualToAnchor:composerWrap.leadingAnchor constant:13],
            [placeholder.trailingAnchor constraintLessThanOrEqualToAnchor:composerWrap.trailingAnchor constant:-13]]];
        self.commentComposer = composer;
        self.commentPlaceholder = placeholder;
        [commentsInner addArrangedSubview:composerWrap];
        UILabel *counter = [UILabel new];
        counter.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        counter.textColor = [UIColor colorWithWhite:1 alpha:.55];
        counter.textAlignment = NSTextAlignmentRight;
        counter.numberOfLines = 0;
        self.commentCounter = counter;
        [commentsInner addArrangedSubview:counter];
        UIButton *post = [UIButton buttonWithType:UIButtonTypeSystem];
        post.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBlack];
        post.titleLabel.textAlignment = NSTextAlignmentCenter;
        post.titleLabel.numberOfLines = 0;
        [post setTitle:NSLocalizedString(@"BRSlot.Lounge.CommentPost", nil) forState:UIControlStateNormal];
        [post setTitleColor:[UIColor colorWithRed:.16 green:.08 blue:.02 alpha:1] forState:UIControlStateNormal];
        post.backgroundColor = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1];
        post.layer.cornerRadius = 12;
        post.contentEdgeInsets = UIEdgeInsetsMake(10, 16, 10, 16);
        [post addTarget:self action:@selector(postCommentTapped) forControlEvents:UIControlEventTouchUpInside];
        self.commentPostButton = post;
        [commentsInner addArrangedSubview:post];
        UILabel *commentStatus = [UILabel new];
        commentStatus.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        commentStatus.textColor = [UIColor colorWithRed:1 green:.55 blue:.45 alpha:1];
        commentStatus.textAlignment = NSTextAlignmentCenter;
        commentStatus.numberOfLines = 0;
        commentStatus.hidden = YES;
        self.commentStatus = commentStatus;
        [commentsInner addArrangedSubview:commentStatus];
        // Inline styled confirm for delete / report — never a system
        // alert on this screen.
        UIView *confirmBox = [UIView new];
        confirmBox.backgroundColor = [UIColor colorWithWhite:1 alpha:.07];
        confirmBox.layer.cornerRadius = 12;
        confirmBox.layer.borderWidth = 1;
        confirmBox.layer.borderColor = [UIColor colorWithRed:1 green:.45 blue:.4 alpha:.4].CGColor;
        confirmBox.translatesAutoresizingMaskIntoConstraints = NO;
        UIStackView *confirmInner = [UIStackView new];
        confirmInner.axis = UILayoutConstraintAxisVertical;
        confirmInner.spacing = 10;
        confirmInner.translatesAutoresizingMaskIntoConstraints = NO;
        [confirmBox addSubview:confirmInner];
        [NSLayoutConstraint activateConstraints:@[
            [confirmInner.topAnchor constraintEqualToAnchor:confirmBox.topAnchor constant:12],
            [confirmInner.bottomAnchor constraintEqualToAnchor:confirmBox.bottomAnchor constant:-12],
            [confirmInner.leadingAnchor constraintEqualToAnchor:confirmBox.leadingAnchor constant:12],
            [confirmInner.trailingAnchor constraintEqualToAnchor:confirmBox.trailingAnchor constant:-12]]];
        UILabel *confirmLabel = [UILabel new];
        confirmLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        confirmLabel.textColor = UIColor.whiteColor;
        confirmLabel.textAlignment = NSTextAlignmentCenter;
        confirmLabel.numberOfLines = 0;
        self.commentConfirmLabel = confirmLabel;
        [confirmInner addArrangedSubview:confirmLabel];
        UIStackView *confirmButtons = [UIStackView new];
        confirmButtons.axis = UILayoutConstraintAxisHorizontal;
        confirmButtons.spacing = 10;
        confirmButtons.distribution = UIStackViewDistributionFillEqually;
        UIButton *confirmButton = [UIButton buttonWithType:UIButtonTypeSystem];
        confirmButton.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBlack];
        confirmButton.titleLabel.textAlignment = NSTextAlignmentCenter;
        confirmButton.titleLabel.numberOfLines = 0;
        confirmButton.layer.cornerRadius = 10;
        confirmButton.contentEdgeInsets = UIEdgeInsetsMake(9, 12, 9, 12);
        [confirmButton addTarget:self action:@selector(commentConfirmTapped) forControlEvents:UIControlEventTouchUpInside];
        self.commentConfirmButton = confirmButton;
        [confirmButtons addArrangedSubview:confirmButton];
        UIButton *confirmCancel = [UIButton buttonWithType:UIButtonTypeSystem];
        confirmCancel.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBlack];
        confirmCancel.titleLabel.textAlignment = NSTextAlignmentCenter;
        confirmCancel.titleLabel.numberOfLines = 0;
        [confirmCancel setTitle:NSLocalizedString(@"BRSlot.Lounge.Cancel", nil) forState:UIControlStateNormal];
        [confirmCancel setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        confirmCancel.backgroundColor = [UIColor colorWithWhite:1 alpha:.12];
        confirmCancel.layer.cornerRadius = 10;
        confirmCancel.contentEdgeInsets = UIEdgeInsetsMake(9, 12, 9, 12);
        [confirmCancel addTarget:self action:@selector(commentConfirmCancelTapped) forControlEvents:UIControlEventTouchUpInside];
        [confirmButtons addArrangedSubview:confirmCancel];
        [confirmInner addArrangedSubview:confirmButtons];
        confirmBox.hidden = YES;
        self.commentConfirmBox = confirmBox;
        [commentsInner addArrangedSubview:confirmBox];
        UIStackView *commentRows = [UIStackView new];
        commentRows.axis = UILayoutConstraintAxisVertical;
        commentRows.spacing = 12;
        self.commentsStack = commentRows;
        [commentsInner addArrangedSubview:commentRows];
        [stack addArrangedSubview:commentsCard];
        [self updateCommentComposerState];
    }
    // Power packs card: starts hidden and is only revealed on your own
    // profile, when like_status answers is_self. Buying charges coins
    // server-side; this card just renders the counts and countdowns the
    // server reports.
    UIView *packsCard = [UIView new];
    packsCard.backgroundColor = [UIColor colorWithRed:.13 green:.045 blue:.23 alpha:1];
    packsCard.layer.cornerRadius = 18;
    packsCard.layer.borderWidth = 1;
    packsCard.layer.borderColor = [UIColor colorWithRed:1 green:.75 blue:.18 alpha:.4].CGColor;
    packsCard.translatesAutoresizingMaskIntoConstraints = NO;
    UIStackView *packsStack = [UIStackView new];
    packsStack.axis = UILayoutConstraintAxisVertical;
    packsStack.spacing = 2;
    packsStack.translatesAutoresizingMaskIntoConstraints = NO;
    [packsCard addSubview:packsStack];
    [NSLayoutConstraint activateConstraints:@[
        [packsStack.topAnchor constraintEqualToAnchor:packsCard.topAnchor constant:14],
        [packsStack.bottomAnchor constraintEqualToAnchor:packsCard.bottomAnchor constant:-14],
        [packsStack.leadingAnchor constraintEqualToAnchor:packsCard.leadingAnchor constant:18],
        [packsStack.trailingAnchor constraintEqualToAnchor:packsCard.trailingAnchor constant:-18]]];
    [self addSectionHeaderToStack:packsStack text:NSLocalizedString(@"BRSlot.Lounge.PacksSection", nil)];
    self.givingPackDetail = [self addPackRowToStack:packsStack flavor:@"giving" title:NSLocalizedString(@"BRSlot.Lounge.PacksGiving", nil)];
    self.receivingPackDetail = [self addPackRowToStack:packsStack flavor:@"receiving" title:NSLocalizedString(@"BRSlot.Lounge.PacksReceiving", nil)];
    UILabel *packMessage = [UILabel new];
    packMessage.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    packMessage.textColor = [UIColor colorWithRed:1 green:.55 blue:.45 alpha:1];
    packMessage.numberOfLines = 0;
    self.packMessage = packMessage;
    [packsStack addArrangedSubview:packMessage];
    packsCard.hidden = YES;
    self.packsCard = packsCard;
    [stack addArrangedSubview:packsCard];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.topAnchor constant:24],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.bottomAnchor constant:-32],
        [stack.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:22],
        [stack.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-22],
        [close.topAnchor constraintEqualToAnchor:safe.topAnchor constant:10],
        [close.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        [close.widthAnchor constraintEqualToConstant:36],
        [close.heightAnchor constraintEqualToConstant:36]]];
    if (self.playerID.length && self.likesRequest) { [self refreshLikeStatus]; [self refreshProfileComments]; }
}
- (void)closeTapped { [self dismissViewControllerAnimated:YES completion:nil]; }
// The charge a like carries at a pack count: no packs is ×1, every pack
// doubles in — 1 pack ×2, 10 packs ×20.
- (UIImageView *)chargeIconViewForArt:(NSString *)name symbol:(NSString *)symbol tint:(UIColor *)tint {
    UIImage *image = BRChatBundledArtImage(name) ?: [[UIImage systemImageNamed:symbol] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    UIImageView *icon = [[UIImageView alloc] initWithImage:image];
    icon.contentMode = UIViewContentModeScaleAspectFit;
    icon.tintColor = tint;
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    [icon.widthAnchor constraintEqualToConstant:30].active = YES;
    [icon.heightAnchor constraintEqualToConstant:30].active = YES;
    return icon;
}
- (UILabel *)chargeCountLabelWithValue:(id)value {
    UILabel *label = [UILabel new];
    label.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    label.textColor = UIColor.whiteColor;
    label.text = [NSString stringWithFormat:@"× %@", [self formattedNumber:value]];
    return label;
}
- (void)updateChargeCounts:(NSDictionary *)json {
    self.givingChargeCount.text = [NSString stringWithFormat:@"× %@", [self formattedNumber:json[@"packs_giving"]]];
    self.receivingChargeCount.text = [NSString stringWithFormat:@"× %@", [self formattedNumber:json[@"packs_receiving"]]];
}
- (UILabel *)addPackRowToStack:(UIStackView *)stack flavor:(NSString *)flavor title:(NSString *)title {
    UIView *row = [UIView new];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    // Each flavor carries its artwork: thumbs-up for giving packs, heart
    // for receiving packs.
    UIImage *flavorArt = BRChatBundledArtImage([flavor isEqualToString:@"receiving"] ? @"like_heart" : @"like_thumb");
    UIImageView *icon = nil;
    if (flavorArt) {
        icon = [[UIImageView alloc] initWithImage:flavorArt];
        icon.translatesAutoresizingMaskIntoConstraints = NO;
        icon.contentMode = UIViewContentModeScaleAspectFit;
        [row addSubview:icon];
    }
    UILabel *name = [UILabel new];
    name.text = title;
    name.numberOfLines = 0;
    [name setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    name.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    name.textColor = [UIColor colorWithWhite:.88 alpha:1];
    name.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:name];
    UILabel *detail = [UILabel new];
    detail.numberOfLines = 0;
    [detail setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    detail.font = [UIFont systemFontOfSize:13];
    detail.textColor = [UIColor colorWithWhite:.6 alpha:1];
    detail.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:detail];
    UIButton *buy = [UIButton buttonWithType:UIButtonTypeSystem];
    buy.translatesAutoresizingMaskIntoConstraints = NO;
    buy.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBlack];
    [buy setTitle:[NSString stringWithFormat:NSLocalizedString(@"BRSlot.Lounge.PacksBuy", nil), [self formattedNumber:@(BRChatLikePackPriceCoins)]] forState:UIControlStateNormal];
    [buy setTitleColor:[UIColor colorWithRed:.16 green:.08 blue:.02 alpha:1] forState:UIControlStateNormal];
    buy.backgroundColor = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1];
    buy.layer.cornerRadius = 10;
    buy.contentEdgeInsets = UIEdgeInsetsMake(8, 12, 8, 12);
    buy.accessibilityIdentifier = flavor;
    [buy addTarget:self action:@selector(buyPackTapped:) forControlEvents:UIControlEventTouchUpInside];
    [row addSubview:buy];
    NSMutableArray<NSLayoutConstraint *> *rowConstraints = [NSMutableArray arrayWithObjects:
        [name.topAnchor constraintEqualToAnchor:row.topAnchor constant:8],
        [detail.leadingAnchor constraintEqualToAnchor:name.leadingAnchor],
        [detail.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:2],
        [detail.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-8],
        [buy.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [buy.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [buy.leadingAnchor constraintGreaterThanOrEqualToAnchor:name.trailingAnchor constant:12],
        [name.trailingAnchor constraintLessThanOrEqualToAnchor:buy.leadingAnchor constant:-12],
        [detail.trailingAnchor constraintLessThanOrEqualToAnchor:buy.leadingAnchor constant:-12], nil];
    if (icon) {
        [rowConstraints addObjectsFromArray:@[
            [icon.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
            [icon.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [icon.widthAnchor constraintEqualToConstant:40],
            [icon.heightAnchor constraintEqualToConstant:40],
            [name.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:10]]];
    } else {
        [rowConstraints addObject:[name.leadingAnchor constraintEqualToAnchor:row.leadingAnchor]];
    }
    [NSLayoutConstraint activateConstraints:rowConstraints];
    [stack addArrangedSubview:row];
    return detail;
}
- (void)updatePackDetail:(UILabel *)label count:(NSInteger)count nextExpiry:(id)nextExpiry {
    if (!label) return;
    if (count <= 0) { label.text = NSLocalizedString(@"BRSlot.Lounge.PacksNoneActive", nil); return; }
    NSString *text = [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Lounge.PacksActive", nil), [self formattedNumber:@(count)]];
    NSDate *expiry = BRChatDateFromISO8601(nextExpiry);
    if (expiry) text = [text stringByAppendingFormat:@" · %@", [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Lounge.PacksNextEnds", nil), BRChatDurationText([expiry timeIntervalSinceNow])]];
    label.text = text;
}
- (void)renderLikeLog:(NSArray *)entries {
    if (!self.likeLogStack) return;
    // Drop everything after the section header (arranged index 0).
    while (self.likeLogStack.arrangedSubviews.count > 1) {
        UIView *extra = self.likeLogStack.arrangedSubviews.lastObject;
        [self.likeLogStack removeArrangedSubview:extra];
        [extra removeFromSuperview];
    }
    if (!entries.count) {
        UILabel *empty = [UILabel new];
        empty.text = NSLocalizedString(@"BRSlot.Lounge.LikeLogEmpty", nil);
        empty.font = [UIFont systemFontOfSize:13];
        empty.textColor = [UIColor colorWithWhite:1 alpha:.5];
        [self.likeLogStack addArrangedSubview:empty];
        return;
    }
    NSDateFormatter *timeFormat = [NSDateFormatter new];
    timeFormat.timeStyle = NSDateFormatterShortStyle;
    for (id entry in entries) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        [self.likeLogStack addArrangedSubview:[self likeLogRowForEntry:entry timeFormat:timeFormat]];
    }
}
- (UIView *)likeLogRowForEntry:(NSDictionary *)entry timeFormat:(NSDateFormatter *)timeFormat {
    NSString *name = BRChatString(entry[@"name"]);
    if (!name.length) name = NSLocalizedString(@"BRSlot.Lounge.PlayerFallback", nil);
    NSInteger weight = BRChatInteger(entry[@"weight"]);
    UIView *row = [UIView new];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    UILabel *label = [UILabel new];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.font = [UIFont systemFontOfSize:14];
    label.textColor = [UIColor colorWithWhite:1 alpha:.88];
    if ([BRChatString(entry[@"kind"]) isEqualToString:@"gift"]) {
        BOOL giving = [BRChatString(entry[@"flavor"]) isEqualToString:@"giving"];
        label.text = [NSString stringWithFormat:NSLocalizedString(giving ? @"BRSlot.Lounge.GiftLogGiving" : @"BRSlot.Lounge.GiftLogReceiving", nil), name];
    } else {
        label.text = weight > 1 ? [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Lounge.LikeLogLeftMany", nil), name, [self formattedNumber:@(weight)]]
                                : [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Lounge.LikeLogLeftOne", nil), name];
    }
    [row addSubview:label];
    UILabel *time = [UILabel new];
    time.translatesAutoresizingMaskIntoConstraints = NO;
    time.font = [UIFont systemFontOfSize:12];
    time.textColor = [UIColor colorWithWhite:1 alpha:.5];
    NSDate *when = BRChatDateFromISO8601(entry[@"created_at"]);
    time.text = when ? [timeFormat stringFromDate:when] : @"";
    [row addSubview:time];
    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [label.topAnchor constraintEqualToAnchor:row.topAnchor],
        [label.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
        [time.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [time.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [time.leadingAnchor constraintGreaterThanOrEqualToAnchor:label.trailingAnchor constant:8]]];
    return row;
}
- (void)applyLikeStats:(NSDictionary *)json {
    if (![json isKindOfClass:NSDictionary.class]) return;
    self.likesReceivedValue.text = [self formattedNumber:json[@"likes_received"]];
    self.likesGivenValue.text = [self formattedNumber:json[@"likes_given"]];
    self.chipsValue.text = [self formattedNumber:json[@"coins_balance"]];
    [self updateChargeCounts:json];
    if ([json[@"recent_events"] isKindOfClass:NSArray.class]) [self renderLikeLog:json[@"recent_events"]];
    else if ([json[@"recent_likes"] isKindOfClass:NSArray.class]) [self renderLikeLog:json[@"recent_likes"]];
    [self updatePackDetail:self.givingPackDetail count:BRChatInteger(json[@"packs_giving"]) nextExpiry:json[@"giving_next_expiry"]];
    [self updatePackDetail:self.receivingPackDetail count:BRChatInteger(json[@"packs_receiving"]) nextExpiry:json[@"receiving_next_expiry"]];
}
- (void)refreshLikeButton {
    UIButton *button = self.likeButton;
    if (!button) return;
    if (self.isSelfProfile) { self.likeContainer.hidden = YES; return; }
    self.likeContainer.hidden = NO;
    NSDate *next = BRChatDateFromISO8601(self.nextLikeAt);
    BOOL cooling = next && [next timeIntervalSinceNow] > 0;
    button.enabled = !cooling;
    if (cooling) {
        // Tick while cooling so the countdown text stays live and the
        // button re-enables when the hour expires, without reopening
        // the profile. The timer stops itself once cooling ends.
        if (!self.likeTimer) {
            __weak typeof(self) weakSelf = self;
            self.likeTimer = [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) {
                [weakSelf refreshLikeButton];
            }];
        }
        button.backgroundColor = [UIColor colorWithWhite:1 alpha:.12];
        button.tintColor = [UIColor colorWithWhite:1 alpha:.45];
        self.likeCaption.textColor = [UIColor colorWithWhite:1 alpha:.55];
        self.likeCaption.text = [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Lounge.LikeCooldown", nil), BRChatDurationText([next timeIntervalSinceNow])];
    } else {
        [self.likeTimer invalidate];
        self.likeTimer = nil;
        button.backgroundColor = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1];
        button.tintColor = [UIColor colorWithRed:.16 green:.08 blue:.02 alpha:1];
        self.likeCaption.textColor = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1];
        self.likeCaption.text = self.likeWeight > 1 ? [NSString stringWithFormat:@"+%@", [self formattedNumber:@(self.likeWeight)]] : @"";
    }
}
- (void)refreshLikeStatus {
    __weak typeof(self) weakSelf = self;
    self.likesRequest(@{ @"action": @"like_status", @"target_id": self.playerID }, ^(NSDictionary *json, NSString *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || error || !json) return;
        self.isSelfProfile = BRChatBool(json[@"is_self"]);
        self.likeWeight = BRChatInteger(json[@"like_weight"]);
        self.nextLikeAt = BRChatString(json[@"next_like_at"]);
        if (self.isSelfProfile) self.packsCard.hidden = NO;
        [self applyLikeStats:json];
        [self refreshLikeButton];
    });
}
- (void)likeTapped {
    if (!self.playerID.length || !self.likesRequest) return;
    self.likeButton.enabled = NO;
    __weak typeof(self) weakSelf = self;
    self.likesRequest(@{ @"action": @"like_player", @"target_id": self.playerID }, ^(NSDictionary *json, NSString *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (json[@"next_like_at"]) self.nextLikeAt = BRChatString(json[@"next_like_at"]);
        if (!error && json) {
            self.likesReceivedValue.text = [self formattedNumber:json[@"target_likes_received"]];
            // Re-read the status so the like log gains the new entry.
            [self refreshLikeStatus];
        }
        [self refreshLikeButton];
    });
}
- (void)buyPackTapped:(UIButton *)sender {
    NSString *flavor = sender.accessibilityIdentifier;
    if (!flavor.length || !self.likesRequest) return;
    self.packMessage.text = @"";
    sender.enabled = NO;
    __weak typeof(self) weakSelf = self;
    self.likesRequest(@{ @"action": @"buy_like_pack", @"flavor": flavor }, ^(NSDictionary *json, NSString *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        sender.enabled = YES;
        if (error) {
            self.packMessage.text = error;
            if (json[@"balance"]) self.chipsValue.text = [self formattedNumber:json[@"balance"]];
            return;
        }
        if (!json) return;
        self.chipsValue.text = [self formattedNumber:json[@"balance"]];
        [self updateChargeCounts:json];
        // The buy answer carries counts but not per-flavor expiries;
        // re-read the status so the countdowns stay exact.
        [self refreshLikeStatus];
    });
}
- (void)giftPackTapped:(UITapGestureRecognizer *)tap {
    if (self.isSelfProfile || !self.likesRequest || !self.playerID.length) return;
    NSString *flavor = tap.view.accessibilityIdentifier;
    if (![flavor isEqualToString:@"giving"] && ![flavor isEqualToString:@"receiving"]) return;
    NSString *format = [flavor isEqualToString:@"giving"] ? NSLocalizedString(@"BRSlot.Lounge.GiftGivingConfirm", nil) : NSLocalizedString(@"BRSlot.Lounge.GiftReceivingConfirm", nil);
    NSString *name = self.playerName.length ? self.playerName : NSLocalizedString(@"BRSlot.Lounge.PlayerFallback", nil);
    NSString *message = [NSString stringWithFormat:format, name, [self formattedNumber:@(BRChatLikePackPriceCoins)]];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil message:message preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"BRSlot.Lounge.GiftYes", nil) style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        [self sendGiftPack:flavor];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"BRSlot.Lounge.GiftNo", nil) style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)sendGiftPack:(NSString *)flavor {
    if (!self.likesRequest || !self.playerID.length) return;
    __weak typeof(self) weakSelf = self;
    self.likesRequest(@{ @"action": @"gift_like_pack", @"target_id": self.playerID, @"flavor": flavor }, ^(NSDictionary *json, NSString *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (error) {
            UIAlertController *failed = [UIAlertController alertControllerWithTitle:nil message:error preferredStyle:UIAlertControllerStyleAlert];
            [failed addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"BRSlot.OK", nil) style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:failed animated:YES completion:nil];
            return;
        }
        if (!json) return;
        // Counts, expiries, and the like log (which now includes the
        // gift) all re-read from the status.
        [self refreshLikeStatus];
    });
}

// MARK: - Profile comments
- (void)updateCommentComposerState {
    NSString *text = self.commentComposer.text ?: @"";
    NSString *trimmed = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSUInteger count = BRChatComposedCharacterCount(trimmed);
    self.commentPlaceholder.hidden = text.length > 0;
    self.commentCounter.text = [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Lounge.CommentCounter", nil), @(count), @144];
    self.commentCounter.textColor = count > 144 ? [UIColor colorWithRed:1 green:.45 blue:.4 alpha:1] : [UIColor colorWithWhite:1 alpha:.55];
    BOOL canPost = trimmed.length > 0 && count <= 144 && !self.commentPosting;
    self.commentPostButton.enabled = canPost;
    self.commentPostButton.alpha = canPost ? 1 : .45;
}
- (void)textViewDidChange:(UITextView *)textView {
    if (textView == self.commentComposer) [self updateCommentComposerState];
}
- (void)setCommentStatusText:(NSString *)text isError:(BOOL)isError {
    self.commentStatus.text = text;
    self.commentStatus.textColor = isError ? [UIColor colorWithRed:1 green:.55 blue:.45 alpha:1] : [UIColor colorWithRed:.55 green:1 blue:.72 alpha:1];
    self.commentStatus.hidden = !text.length;
}
// The comment actions answer with a machine code in the error field
// (empty / too_long / duplicate / rate_limited); anything that reads
// like a sentence is already a localized message (sign-in, network)
// and shows as-is.
- (NSString *)commentErrorTextForError:(NSString *)error fallbackKey:(NSString *)fallbackKey {
    if ([error isEqualToString:@"empty"]) return NSLocalizedString(@"BRSlot.Lounge.CommentErrorEmpty", nil);
    if ([error isEqualToString:@"too_long"]) return NSLocalizedString(@"BRSlot.Lounge.CommentErrorTooLong", nil);
    if ([error isEqualToString:@"duplicate"]) return NSLocalizedString(@"BRSlot.Lounge.CommentErrorDuplicate", nil);
    if ([error isEqualToString:@"rate_limited"]) return NSLocalizedString(@"BRSlot.Lounge.CommentErrorRateLimited", nil);
    if (error.length && [error rangeOfString:@" "].location != NSNotFound) return error;
    return NSLocalizedString(fallbackKey, nil);
}
- (void)refreshProfileComments {
    if (!self.playerID.length || !self.likesRequest || !self.commentsStack) return;
    __weak typeof(self) weakSelf = self;
    self.likesRequest(@{ @"action": @"list_profile_comments", @"target_id": self.playerID }, ^(NSDictionary *json, NSString *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (error || !json) {
            [self setCommentStatusText:[self commentErrorTextForError:error fallbackKey:@"BRSlot.Lounge.CommentLoadError"] isError:YES];
            if (!self.commentsStack.arrangedSubviews.count) [self renderProfileComments:@[]];
            return;
        }
        id rawComments = json[@"comments"];
        NSArray *comments = [rawComments isKindOfClass:NSArray.class] ? (NSArray *)rawComments : @[];
        [self renderProfileComments:comments];
    });
}
- (void)renderProfileComments:(NSArray *)comments {
    if (!self.commentsStack) return;
    while (self.commentsStack.arrangedSubviews.count) {
        UIView *extra = self.commentsStack.arrangedSubviews.lastObject;
        [self.commentsStack removeArrangedSubview:extra];
        [extra removeFromSuperview];
    }
    if (!comments.count) {
        UILabel *empty = [UILabel new];
        empty.text = NSLocalizedString(@"BRSlot.Lounge.CommentEmpty", nil);
        empty.font = [UIFont systemFontOfSize:13];
        empty.textColor = [UIColor colorWithWhite:1 alpha:.5];
        empty.numberOfLines = 0;
        [self.commentsStack addArrangedSubview:empty];
        return;
    }
    NSDateFormatter *timeFormat = [NSDateFormatter new];
    timeFormat.dateStyle = NSDateFormatterShortStyle;
    timeFormat.timeStyle = NSDateFormatterShortStyle;
    for (id rawEntry in comments) {
        if (![rawEntry isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *entry = (NSDictionary *)rawEntry;
        [self.commentsStack addArrangedSubview:[self commentRowForEntry:entry timeFormat:timeFormat]];
    }
}
- (UIButton *)commentActionButtonWithTitle:(NSString *)title color:(UIColor *)color commentID:(NSString *)commentID action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    button.titleLabel.textAlignment = NSTextAlignmentCenter;
    button.titleLabel.numberOfLines = 0;
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:color forState:UIControlStateNormal];
    button.backgroundColor = [UIColor colorWithWhite:1 alpha:.08];
    button.layer.cornerRadius = 8;
    button.contentEdgeInsets = UIEdgeInsetsMake(6, 12, 6, 12);
    [button setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    button.accessibilityIdentifier = commentID;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}
- (UIView *)commentRowForEntry:(NSDictionary *)entry timeFormat:(NSDateFormatter *)timeFormat {
    NSString *name = BRChatString(entry[@"display_name"]);
    if (!name.length) name = NSLocalizedString(@"BRSlot.Lounge.PlayerFallback", nil);
    id rawID = entry[@"id"];
    NSString *commentID = BRChatString(rawID);
    if (!commentID.length && [rawID isKindOfClass:NSNumber.class]) commentID = [(NSNumber *)rawID stringValue];
    UIStackView *row = [UIStackView new];
    row.axis = UILayoutConstraintAxisVertical;
    row.spacing = 5;
    UIView *separator = [UIView new];
    separator.backgroundColor = [UIColor colorWithWhite:1 alpha:.09];
    [separator.heightAnchor constraintEqualToConstant:1].active = YES;
    [row addArrangedSubview:separator];
    UIStackView *header = [UIStackView new];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 10;
    UIImageView *avatar = [UIImageView new];
    avatar.image = [UIImage systemImageNamed:@"person.crop.circle.fill"];
    avatar.tintColor = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1];
    avatar.contentMode = UIViewContentModeScaleAspectFill;
    avatar.clipsToBounds = YES;
    avatar.layer.cornerRadius = 15;
    avatar.backgroundColor = [UIColor colorWithWhite:1 alpha:.07];
    [avatar setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [avatar.widthAnchor constraintEqualToConstant:30].active = YES;
    [avatar.heightAnchor constraintEqualToConstant:30].active = YES;
    [header addArrangedSubview:avatar];
    NSString *avatarURL = BRChatString(entry[@"avatar_url"]);
    if (avatarURL.length) {
        __weak UIImageView *weakAvatar = avatar;
        [BRSlotChatBar loadAvatarThumbnailForURL:avatarURL points:30 completion:^(UIImage *image) { if (image) { weakAvatar.image = image; weakAvatar.tintColor = nil; } }];
    }
    UIStackView *nameTime = [UIStackView new];
    nameTime.axis = UILayoutConstraintAxisVertical;
    nameTime.spacing = 1;
    UILabel *nameLabel = [UILabel new];
    nameLabel.text = name;
    nameLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    nameLabel.textColor = UIColor.whiteColor;
    nameLabel.numberOfLines = 0;
    [nameTime addArrangedSubview:nameLabel];
    UILabel *timeLabel = [UILabel new];
    NSDate *when = BRChatDateFromISO8601(entry[@"created_at"]);
    timeLabel.text = when ? [timeFormat stringFromDate:when] : @"";
    timeLabel.font = [UIFont systemFontOfSize:12];
    timeLabel.textColor = [UIColor colorWithWhite:1 alpha:.5];
    timeLabel.numberOfLines = 0;
    [nameTime addArrangedSubview:timeLabel];
    [header addArrangedSubview:nameTime];
    [row addArrangedSubview:header];
    UILabel *body = [UILabel new];
    body.text = BRChatString(entry[@"body"]) ?: @"";
    body.font = [UIFont systemFontOfSize:15];
    body.textColor = [UIColor colorWithWhite:1 alpha:.9];
    body.numberOfLines = 0;
    [row addArrangedSubview:body];
    BOOL canDelete = BRChatBool(entry[@"can_delete"]);
    BOOL mine = BRChatBool(entry[@"mine"]);
    if (commentID.length && (canDelete || !mine)) {
        UIStackView *actions = [UIStackView new];
        actions.axis = UILayoutConstraintAxisHorizontal;
        actions.alignment = UIStackViewAlignmentCenter;
        actions.spacing = 10;
        if (canDelete) [actions addArrangedSubview:[self commentActionButtonWithTitle:NSLocalizedString(@"BRSlot.Lounge.Delete", nil) color:[UIColor colorWithRed:1 green:.55 blue:.45 alpha:1] commentID:commentID action:@selector(commentDeleteTapped:)]];
        if (!mine) [actions addArrangedSubview:[self commentActionButtonWithTitle:NSLocalizedString(@"BRSlot.Lounge.Report", nil) color:[UIColor colorWithWhite:1 alpha:.65] commentID:commentID action:@selector(commentReportTapped:)]];
        UIView *spacer = [UIView new];
        [spacer setContentHuggingPriority:1 forAxis:UILayoutConstraintAxisHorizontal];
        [actions addArrangedSubview:spacer];
        [row addArrangedSubview:actions];
    }
    return row;
}
- (void)postCommentTapped {
    NSString *body = [self.commentComposer.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!body.length || BRChatComposedCharacterCount(body) > 144 || self.commentPosting) return;
    if (!self.playerID.length || !self.likesRequest) return;
    self.commentPosting = YES;
    [self updateCommentComposerState];
    [self setCommentStatusText:nil isError:YES];
    __weak typeof(self) weakSelf = self;
    self.likesRequest(@{ @"action": @"post_profile_comment", @"target_id": self.playerID, @"body": body }, ^(NSDictionary *json, NSString *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        self.commentPosting = NO;
        if (error || !json) {
            [self setCommentStatusText:[self commentErrorTextForError:error fallbackKey:@"BRSlot.Lounge.CommentErrorGeneric"] isError:YES];
            [self updateCommentComposerState];
            return;
        }
        self.commentComposer.text = @"";
        [self updateCommentComposerState];
        [self refreshProfileComments];
    });
}
- (void)showCommentConfirmForID:(NSString *)commentID isDelete:(BOOL)isDelete {
    if (!commentID.length) return;
    self.pendingCommentID = commentID;
    self.pendingCommentIsDelete = isDelete;
    self.commentConfirmLabel.text = NSLocalizedString(isDelete ? @"BRSlot.Lounge.CommentDeleteConfirm" : @"BRSlot.Lounge.CommentReportConfirm", nil);
    [self.commentConfirmButton setTitle:NSLocalizedString(isDelete ? @"BRSlot.Lounge.Delete" : @"BRSlot.Lounge.Report", nil) forState:UIControlStateNormal];
    [self.commentConfirmButton setTitleColor:isDelete ? UIColor.whiteColor : [UIColor colorWithRed:.16 green:.08 blue:.02 alpha:1] forState:UIControlStateNormal];
    self.commentConfirmButton.backgroundColor = isDelete ? [UIColor colorWithRed:.75 green:.22 blue:.2 alpha:1] : [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1];
    self.commentConfirmBox.hidden = NO;
    [self scrollProfileViewVisible:self.commentConfirmBox];
}
- (void)commentDeleteTapped:(UIButton *)sender { [self showCommentConfirmForID:sender.accessibilityIdentifier isDelete:YES]; }
- (void)commentReportTapped:(UIButton *)sender { [self showCommentConfirmForID:sender.accessibilityIdentifier isDelete:NO]; }
- (void)commentConfirmCancelTapped {
    self.pendingCommentID = nil;
    self.commentConfirmBox.hidden = YES;
}
- (void)commentConfirmTapped {
    NSString *commentID = self.pendingCommentID;
    BOOL isDelete = self.pendingCommentIsDelete;
    self.pendingCommentID = nil;
    self.commentConfirmBox.hidden = YES;
    if (!commentID.length || !self.likesRequest) return;
    NSDictionary *params = @{ @"action": isDelete ? @"delete_profile_comment" : @"report_profile_comment", @"comment_id": commentID };
    __weak typeof(self) weakSelf = self;
    self.likesRequest(params, ^(NSDictionary *json, NSString *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (error || !json) {
            [self setCommentStatusText:[self commentErrorTextForError:error fallbackKey:@"BRSlot.Lounge.CommentActionError"] isError:YES];
            return;
        }
        if (isDelete) [self setCommentStatusText:nil isError:YES];
        else [self setCommentStatusText:NSLocalizedString(@"BRSlot.Lounge.CommentReported", nil) isError:NO];
        [self refreshProfileComments];
    });
}
- (void)scrollProfileViewVisible:(UIView *)view {
    if (!view || !self.profileScrollView) return;
    [self.view layoutIfNeeded];
    CGRect rect = [view convertRect:view.bounds toView:self.profileScrollView];
    [self.profileScrollView scrollRectToVisible:CGRectInset(rect, 0, -14) animated:YES];
}
// The profile scroll view had no keyboard handling; the composer sits
// far down the page, so inset for the keyboard and bring the composer
// into view instead of letting the keyboard cover it.
- (void)profileKeyboardWillChangeFrame:(NSNotification *)note {
    NSDictionary *info = [note.userInfo isKindOfClass:NSDictionary.class] ? note.userInfo : nil;
    id rawFrame = info[UIKeyboardFrameEndUserInfoKey];
    if (![rawFrame isKindOfClass:NSValue.class]) return;
    CGRect keyboardFrame = [(NSValue *)rawFrame CGRectValue];
    CGFloat overlap = EZKeyboardOverlapInView(self.view, keyboardFrame);
    id rawDuration = info[UIKeyboardAnimationDurationUserInfoKey];
    NSTimeInterval duration = [rawDuration isKindOfClass:NSNumber.class] ? [(NSNumber *)rawDuration doubleValue] : .25;
    [UIView animateWithDuration:duration animations:^{
        UIEdgeInsets insets = self.profileScrollView.contentInset;
        insets.bottom = overlap;
        self.profileScrollView.contentInset = insets;
        self.profileScrollView.scrollIndicatorInsets = insets;
    } completion:^(BOOL finished) {
        if (overlap > 0 && self.commentComposer.isFirstResponder) [self scrollProfileViewVisible:self.commentComposer];
    }];
}
- (void)profileKeyboardWillHide:(NSNotification *)note {
    NSDictionary *info = [note.userInfo isKindOfClass:NSDictionary.class] ? note.userInfo : nil;
    id rawDuration = info[UIKeyboardAnimationDurationUserInfoKey];
    NSTimeInterval duration = [rawDuration isKindOfClass:NSNumber.class] ? [(NSNumber *)rawDuration doubleValue] : .25;
    [UIView animateWithDuration:duration animations:^{
        UIEdgeInsets insets = self.profileScrollView.contentInset;
        insets.bottom = 0;
        self.profileScrollView.contentInset = insets;
        self.profileScrollView.scrollIndicatorInsets = insets;
    }];
}
- (void)dealloc {
    [self.likeTimer invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}
@end

// Reusable lounge message cell. Cells used to be allocated fresh for
// every row on every scroll/reload, always starting from the trophy
// placeholder and swapping the avatar in asynchronously -- that swap
// is the flicker. Reuse plus a synchronous cache lookup means a row
// for a known face never shows the placeholder at all.
@interface BRChatMessageCell : UITableViewCell
@property (nonatomic, strong) UIImageView *avatarView;
@property (nonatomic, strong) UILabel *initialLabel;
// The message this cell currently shows, rewritten on every
// cellForRow and cleared in prepareForReuse, so an avatar tap always
// opens the player whose face is on screen -- never a previous row's.
@property (nonatomic, copy) NSDictionary *message;
// Set alongside message for tappable (non-house-host) rows; nil
// disables the avatar tap. Receives the cell's current message.
@property (nonatomic, copy) void (^avatarTapHandler)(NSDictionary *message);
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *bodyLabel;
@property (nonatomic, copy) NSString *avatarIdentity;
@property (nonatomic) BOOL avatarIsPlaceholder;
@property (nonatomic) NSUInteger loadGeneration;
@end
@implementation BRChatMessageCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    if ((self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        self.layer.cornerRadius = 12;
        _avatarView = [UIImageView new];
        _avatarView.tintColor = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1];
        _avatarView.contentMode = UIViewContentModeScaleAspectFill;
        _avatarView.clipsToBounds = YES;
        _avatarView.layer.cornerRadius = 17;
        _avatarView.translatesAutoresizingMaskIntoConstraints = NO;
        [_avatarView setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [_avatarView setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
        [_avatarView setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [_avatarView setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
        _nameLabel = [UILabel new];
        _nameLabel.numberOfLines = 0;
        _nameLabel.lineBreakMode = NSLineBreakByWordWrapping;
        _nameLabel.adjustsFontSizeToFitWidth = NO;
        _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _bodyLabel = [UILabel new];
        _bodyLabel.textColor = [UIColor colorWithWhite:.83 alpha:1];
        _bodyLabel.font = [UIFont systemFontOfSize:13];
        _bodyLabel.numberOfLines = 0;
        _bodyLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _initialLabel = [UILabel new];
        _initialLabel.textAlignment = NSTextAlignmentCenter;
        _initialLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBlack];
        _initialLabel.textColor = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1];
        _initialLabel.backgroundColor = [UIColor colorWithWhite:1 alpha:.10];
        _initialLabel.clipsToBounds = YES;
        _initialLabel.layer.cornerRadius = 17;
        _initialLabel.hidden = YES;
        _initialLabel.translatesAutoresizingMaskIntoConstraints = NO;
        // Avatar tap opens that player's profile. Interaction starts
        // off; cellForRow turns it on only for rows with a profile
        // (never the house host). The initial label sits over the
        // avatar, so it needs the same gesture for players with no
        // photo yet.
        _avatarView.userInteractionEnabled = NO;
        [_avatarView addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(avatarTapped)]];
        _initialLabel.userInteractionEnabled = NO;
        [_initialLabel addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(avatarTapped)]];
        [self.contentView addSubview:_avatarView];
        [self.contentView addSubview:_initialLabel];
        [self.contentView addSubview:_nameLabel];
        [self.contentView addSubview:_bodyLabel];
        [NSLayoutConstraint activateConstraints:@[
            [_avatarView.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:12],
            [_avatarView.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:8],
            [_avatarView.widthAnchor constraintEqualToConstant:34],
            [_avatarView.heightAnchor constraintEqualToConstant:34],
            [_avatarView.bottomAnchor constraintLessThanOrEqualToAnchor:self.contentView.bottomAnchor constant:-8],
            [_initialLabel.leadingAnchor constraintEqualToAnchor:_avatarView.leadingAnchor],
            [_initialLabel.trailingAnchor constraintEqualToAnchor:_avatarView.trailingAnchor],
            [_initialLabel.topAnchor constraintEqualToAnchor:_avatarView.topAnchor],
            [_initialLabel.bottomAnchor constraintEqualToAnchor:_avatarView.bottomAnchor],
            [_nameLabel.leadingAnchor constraintEqualToAnchor:_avatarView.trailingAnchor constant:10],
            [_nameLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-12],
            [_nameLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:8],
            [_bodyLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
            [_bodyLabel.trailingAnchor constraintEqualToAnchor:_nameLabel.trailingAnchor],
            [_bodyLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:2],
            [_bodyLabel.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-8]]];
    }
    return self;
}
- (void)avatarTapped {
    if (self.avatarTapHandler && self.message) self.avatarTapHandler(self.message);
}
- (void)prepareForReuse {
    [super prepareForReuse];
    self.message = nil;
    self.avatarTapHandler = nil;
    // Invalidate any in-flight avatar load so a stale completion can
    // never paint the previous row's face. The image itself is kept:
    // configure decides, and a row for the same player keeps its
    // avatar instead of resetting to the placeholder.
    self.loadGeneration++;
}
@end

@interface BRSlotChatBar () <UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate>
@property (nonatomic, copy) NSString *roomID;
@property (nonatomic, strong) UIView *collapsedView;
@property (nonatomic, strong) UILabel *latestLabel;
@property (nonatomic, strong) UIView *expandedView;
@property (nonatomic, strong) UILabel *presenceLabel;
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) UITextField *composer;
@property (nonatomic, strong) NSLayoutConstraint *heightConstraint;
@property (nonatomic, strong) NSLayoutConstraint *bottomConstraint;
@property (nonatomic, copy) NSArray<NSDictionary *> *messages;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, strong) NSTimer *hostTimer;
@property (nonatomic) BOOL loading;
@property (nonatomic) BOOL expanded;
@property (nonatomic) BOOL started;
@property (nonatomic) BOOL justSent;
@property (nonatomic) BOOL hasProfile;
@property (nonatomic, strong) UIImage *pendingAvatar;
@property (nonatomic) BOOL musicEnabled;
@property (nonatomic, copy) NSString *profileName;
@property (nonatomic, copy) NSString *profileStatus;
@property (nonatomic, copy) NSString *profileAvatarURL;
@property (nonatomic) NSInteger profileVipPoints;
@property (nonatomic) BOOL profileVipPointsLoaded;
// YES while a chat avatar tap's player_profile fetch is in flight, so
// a double tap cannot stack two profile sheets.
@property (nonatomic) BOOL openingPlayerProfile;
@end

@implementation BRSlotChatBar

- (instancetype)initWithRoomID:(NSString *)roomID {
    if ((self = [super initWithFrame:CGRectZero])) {
        _roomID = [roomID copy];
        _messages = @[];
        self.backgroundColor = [UIColor colorWithRed:.14 green:.055 blue:.24 alpha:.97];
        self.layer.cornerRadius = 16;
        self.layer.borderWidth = 1;
        self.layer.borderColor = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:.35].CGColor;
        self.clipsToBounds = YES;
        [self buildCollapsedView];
        [self buildExpandedView];
        self.expandedView.hidden = YES;
        self.expandedView.alpha = 0;
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(keyboardWillChange:) name:UIKeyboardWillChangeFrameNotification object:nil];
    }
    return self;
}

- (void)dealloc {
    [self.pollTimer invalidate];
    [self.hostTimer invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)buildCollapsedView {
    self.collapsedView = [UIView new];
    self.collapsedView.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:self.collapsedView];
    UILabel *icon = [UILabel new]; icon.text = @"💬"; icon.font = [UIFont systemFontOfSize:13]; icon.translatesAutoresizingMaskIntoConstraints = NO; [self.collapsedView addSubview:icon];
    self.latestLabel = [UILabel new];
    self.latestLabel.text = NSLocalizedString(@"BRSlot.Lounge.Connecting", nil);
    self.latestLabel.textColor = [UIColor colorWithWhite:.88 alpha:1];
    self.latestLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    self.latestLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.latestLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.collapsedView addSubview:self.latestLabel];
    UIImageView *chevron = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.up"]];
    chevron.tintColor = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1];
    chevron.contentMode = UIViewContentModeScaleAspectFit;
    chevron.translatesAutoresizingMaskIntoConstraints = NO;
    [self.collapsedView addSubview:chevron];
    UIButton *tap = [UIButton buttonWithType:UIButtonTypeCustom];
    tap.translatesAutoresizingMaskIntoConstraints = NO;
    [tap addTarget:self action:@selector(expandTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.collapsedView addSubview:tap];
    [NSLayoutConstraint activateConstraints:@[
        [self.collapsedView.topAnchor constraintEqualToAnchor:self.topAnchor],
        [self.collapsedView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [self.collapsedView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [self.collapsedView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [icon.leadingAnchor constraintEqualToAnchor:self.collapsedView.leadingAnchor constant:10],
        [icon.centerYAnchor constraintEqualToAnchor:self.collapsedView.centerYAnchor],
        [self.latestLabel.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:7],
        [self.latestLabel.centerYAnchor constraintEqualToAnchor:self.collapsedView.centerYAnchor],
        [self.latestLabel.trailingAnchor constraintEqualToAnchor:chevron.leadingAnchor constant:-6],
        [chevron.trailingAnchor constraintEqualToAnchor:self.collapsedView.trailingAnchor constant:-10],
        [chevron.centerYAnchor constraintEqualToAnchor:self.collapsedView.centerYAnchor],
        [chevron.widthAnchor constraintEqualToConstant:14],
        [chevron.heightAnchor constraintEqualToConstant:14],
        [tap.topAnchor constraintEqualToAnchor:self.collapsedView.topAnchor],
        [tap.bottomAnchor constraintEqualToAnchor:self.collapsedView.bottomAnchor],
        [tap.leadingAnchor constraintEqualToAnchor:self.collapsedView.leadingAnchor],
        [tap.trailingAnchor constraintEqualToAnchor:self.collapsedView.trailingAnchor]]];
}

- (void)buildExpandedView {
    self.expandedView = [UIView new];
    self.expandedView.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:self.expandedView];
    // Header: presence on the left, winners board and collapse on the right.
    self.presenceLabel = [UILabel new]; self.presenceLabel.text = NSLocalizedString(@"BRSlot.Lounge.Connecting", nil); self.presenceLabel.textColor = [UIColor colorWithRed:.55 green:1 blue:.72 alpha:1]; self.presenceLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightBold]; self.presenceLabel.translatesAutoresizingMaskIntoConstraints = NO; [self.expandedView addSubview:self.presenceLabel];
    UIButton *collapse = [UIButton buttonWithType:UIButtonTypeSystem]; [collapse setImage:[UIImage systemImageNamed:@"chevron.down"] forState:UIControlStateNormal]; [collapse setTitle:NSLocalizedString(@"BRSlot.Lounge.Close", nil) forState:UIControlStateNormal]; [collapse setTitleColor:[UIColor colorWithRed:1 green:.78 blue:.2 alpha:1] forState:UIControlStateNormal]; collapse.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold]; collapse.imageEdgeInsets = UIEdgeInsetsMake(0, 0, 0, 4); collapse.tintColor = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1]; [collapse addTarget:self action:@selector(collapseTapped) forControlEvents:UIControlEventTouchUpInside]; collapse.translatesAutoresizingMaskIntoConstraints = NO; [self.expandedView addSubview:collapse];
    UIButton *leaderboard = [UIButton buttonWithType:UIButtonTypeSystem]; [leaderboard setTitle:NSLocalizedString(@"BRSlot.Lounge.Wins", nil) forState:UIControlStateNormal]; [leaderboard setTitleColor:[UIColor colorWithRed:1 green:.78 blue:.2 alpha:1] forState:UIControlStateNormal]; leaderboard.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBlack]; leaderboard.backgroundColor = [UIColor colorWithWhite:1 alpha:.08]; leaderboard.layer.cornerRadius = 9; leaderboard.contentEdgeInsets = UIEdgeInsetsMake(5,10,5,10); [leaderboard addTarget:self action:@selector(showWinnersBoard) forControlEvents:UIControlEventTouchUpInside]; leaderboard.translatesAutoresizingMaskIntoConstraints = NO; [self.expandedView addSubview:leaderboard];
    // Grabber pill at the top centre: signals the panel can be pulled
    // down, and a downward swipe on the header strip collapses it. The
    // bare chevron alone was too easy to miss (feedback: "no dismiss
    // button, doesn't swipe down").
    UIView *grabber = [UIView new]; grabber.backgroundColor = [UIColor colorWithWhite:1 alpha:.55]; grabber.layer.cornerRadius = 2.5; grabber.translatesAutoresizingMaskIntoConstraints = NO; [self.expandedView addSubview:grabber];
    [NSLayoutConstraint activateConstraints:@[[grabber.topAnchor constraintEqualToAnchor:self.expandedView.topAnchor constant:5], [grabber.centerXAnchor constraintEqualToAnchor:self.expandedView.centerXAnchor], [grabber.widthAnchor constraintEqualToConstant:44], [grabber.heightAnchor constraintEqualToConstant:5]]];
    self.presenceLabel.userInteractionEnabled = YES;
    UISwipeGestureRecognizer *headerSwipe = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(collapseTapped)]; headerSwipe.direction = UISwipeGestureRecognizerDirectionDown; [grabber addGestureRecognizer:headerSwipe];
    UISwipeGestureRecognizer *presenceSwipe = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(collapseTapped)]; presenceSwipe.direction = UISwipeGestureRecognizerDirectionDown; [self.presenceLabel addGestureRecognizer:presenceSwipe];
    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain]; self.table.backgroundColor = UIColor.clearColor; self.table.separatorStyle = UITableViewCellSeparatorStyleNone; self.table.dataSource = self; self.table.delegate = self; [self.table registerClass:BRChatMessageCell.class forCellReuseIdentifier:@"BRChatMessage"]; self.table.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive; self.table.estimatedRowHeight = 56; self.table.translatesAutoresizingMaskIntoConstraints = NO; [self.expandedView addSubview:self.table];
    UILabel *note = [UILabel new]; note.text = NSLocalizedString(@"BRSlot.Lounge.Note", nil); note.numberOfLines = 2; note.textAlignment = NSTextAlignmentCenter; note.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium]; note.textColor = [UIColor colorWithWhite:.56 alpha:1]; note.translatesAutoresizingMaskIntoConstraints = NO; [self.expandedView addSubview:note];
    UIView *bar = [UIView new]; bar.backgroundColor = [UIColor colorWithWhite:1 alpha:.08]; bar.layer.cornerRadius = 18; bar.translatesAutoresizingMaskIntoConstraints = NO; [self.expandedView addSubview:bar];
    self.composer = [UITextField new]; self.composer.placeholder = NSLocalizedString(@"BRSlot.Lounge.Composer", nil); self.composer.textColor = UIColor.whiteColor; self.composer.attributedPlaceholder = [[NSAttributedString alloc] initWithString:self.composer.placeholder attributes:@{NSForegroundColorAttributeName:[UIColor colorWithWhite:.62 alpha:1]}]; self.composer.delegate = self; self.composer.returnKeyType = UIReturnKeySend; self.composer.translatesAutoresizingMaskIntoConstraints = NO; [bar addSubview:self.composer];
    UIToolbar *composerAccessory = [UIToolbar new];
    [composerAccessory sizeToFit];
    composerAccessory.barStyle = UIBarStyleBlack;
    UIBarButtonItem *composerFlex = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    UIBarButtonItem *composerDone = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(dismissComposerKeyboard)];
    [composerAccessory setItems:@[composerFlex, composerDone]];
    self.composer.inputAccessoryView = composerAccessory;
    UIButton *send = [UIButton buttonWithType:UIButtonTypeSystem]; [send setImage:[UIImage systemImageNamed:@"paperplane.fill"] forState:UIControlStateNormal]; send.tintColor = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1]; [send addTarget:self action:@selector(send) forControlEvents:UIControlEventTouchUpInside]; send.translatesAutoresizingMaskIntoConstraints = NO; [bar addSubview:send];
    [NSLayoutConstraint activateConstraints:@[
        [self.expandedView.topAnchor constraintEqualToAnchor:self.topAnchor],
        [self.expandedView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [self.expandedView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [self.expandedView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [self.presenceLabel.topAnchor constraintEqualToAnchor:self.expandedView.topAnchor constant:9],
        [self.presenceLabel.leadingAnchor constraintEqualToAnchor:self.expandedView.leadingAnchor constant:12],
        [self.presenceLabel.trailingAnchor constraintLessThanOrEqualToAnchor:leaderboard.leadingAnchor constant:-8],
        [leaderboard.trailingAnchor constraintEqualToAnchor:collapse.leadingAnchor constant:-8],
        [leaderboard.centerYAnchor constraintEqualToAnchor:self.presenceLabel.centerYAnchor],
        [collapse.trailingAnchor constraintEqualToAnchor:self.expandedView.trailingAnchor constant:-8],
        [collapse.centerYAnchor constraintEqualToAnchor:self.presenceLabel.centerYAnchor],
        [collapse.heightAnchor constraintEqualToConstant:26],
        [self.table.topAnchor constraintEqualToAnchor:self.presenceLabel.bottomAnchor constant:6],
        [self.table.leadingAnchor constraintEqualToAnchor:self.expandedView.leadingAnchor constant:6],
        [self.table.trailingAnchor constraintEqualToAnchor:self.expandedView.trailingAnchor constant:-6],
        [self.table.bottomAnchor constraintEqualToAnchor:note.topAnchor constant:-2],
        [note.leadingAnchor constraintEqualToAnchor:self.expandedView.leadingAnchor constant:14],
        [note.trailingAnchor constraintEqualToAnchor:self.expandedView.trailingAnchor constant:-14],
        [note.bottomAnchor constraintEqualToAnchor:bar.topAnchor constant:-3],
        [bar.leadingAnchor constraintEqualToAnchor:self.expandedView.leadingAnchor constant:10],
        [bar.trailingAnchor constraintEqualToAnchor:self.expandedView.trailingAnchor constant:-10],
        [bar.bottomAnchor constraintEqualToAnchor:self.expandedView.bottomAnchor constant:-8],
        [bar.heightAnchor constraintEqualToConstant:44],
        [self.composer.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor constant:14],
        [self.composer.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
        [self.composer.trailingAnchor constraintEqualToAnchor:send.leadingAnchor constant:-8],
        [send.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor constant:-10],
        [send.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
        [send.widthAnchor constraintEqualToConstant:32], [send.heightAnchor constraintEqualToConstant:32]]];
}

- (void)attachToView:(UIView *)view {
    self.translatesAutoresizingMaskIntoConstraints = NO;
    [view addSubview:self];
    UILayoutGuide *safe = view.safeAreaLayoutGuide;
    self.bottomConstraint = [self.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-6];
    self.heightConstraint = [self.heightAnchor constraintEqualToConstant:38];
    [NSLayoutConstraint activateConstraints:@[
        [self.leadingAnchor constraintEqualToAnchor:view.leadingAnchor constant:10],
        [self.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-10],
        self.bottomConstraint, self.heightConstraint]];
}

- (void)start {
    if (self.started) return;
    self.started = YES;
    [self refresh];
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:6 target:self selector:@selector(refresh) userInfo:nil repeats:YES];
    // Every listener can ask for a host turn, but the server atomically permits
    // only one live model response per room every three minutes.
    // Blackjack tables ("bj:" rooms) have their own dealer, Lucky Lou, who is
    // driven by the br-blackjack function, so no lounge host turns are requested.
    if (![self.roomID hasPrefix:@"bj:"]) self.hostTimer = [NSTimer scheduledTimerWithTimeInterval:75 target:self selector:@selector(requestLiveHostTurn) userInfo:nil repeats:YES];
}

- (void)stop {
    self.started = NO;
    [self.pollTimer invalidate]; self.pollTimer = nil;
    [self.hostTimer invalidate]; self.hostTimer = nil;
}

- (void)expandTapped { [self setExpanded:YES animated:YES]; }
- (void)collapseTapped { [self setExpanded:NO animated:YES]; }

// The expanded panel is 62% of the host height, capped at 560pt. With the
// keyboard up that height pushes the panel's top - Close button and grabber -
// off the screen, so the keyboard-up height is capped to leave the top row
// visible.
- (CGFloat)expandedPanelHeightForKeyboardOverlap:(CGFloat)overlap {
    CGFloat hostHeight = self.superview.bounds.size.height;
    CGFloat height = hostHeight > 0 ? MIN(MAX(hostHeight * 0.62, 320), 560) : 420;
    if (overlap > 0) {
        // The header has to clear the navigation bar, not just the top of
        // the screen: the host view runs underneath it, so a flat margin
        // leaves the grabber and Close hidden behind the nav pills.
        CGFloat topMargin = MAX(16, self.superview.safeAreaInsets.top + 8);
        CGFloat maxHeight = hostHeight - overlap + self.superview.safeAreaInsets.bottom - 6 - topMargin;
        height = MIN(height, MAX(maxHeight, 240));
    }
    return height;
}

- (void)setExpanded:(BOOL)expanded animated:(BOOL)animated {
    if (self.expanded == expanded) return;
    self.expanded = expanded;
    if (expanded) {
        self.heightConstraint.constant = [self expandedPanelHeightForKeyboardOverlap:0];
        self.expandedView.hidden = NO;
        [self refresh];
    } else {
        self.heightConstraint.constant = 38;
        self.bottomConstraint.constant = -6;
        [self.composer resignFirstResponder];
    }
    void (^changes)(void) = ^{
        [self.superview layoutIfNeeded];
        self.collapsedView.alpha = expanded ? 0 : 1;
        self.expandedView.alpha = expanded ? 1 : 0;
    };
    void (^done)(BOOL) = ^(BOOL finished) {
        self.collapsedView.hidden = expanded;
        self.expandedView.hidden = !expanded;
        if (expanded) { [self.table reloadData]; [self scrollToBottomAnimated:NO]; }
    };
    if (animated) [UIView animateWithDuration:.28 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:changes completion:done];
    else { changes(); done(YES); }
}

- (void)keyboardWillChange:(NSNotification *)notification {
    if (!self.expanded) return;
    CGRect endFrame = [notification.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGFloat overlap = EZKeyboardOverlapInView(self.superview, endFrame);
    self.bottomConstraint.constant = overlap > 0 ? -(overlap - self.superview.safeAreaInsets.bottom + 6) : -6;
    self.heightConstraint.constant = [self expandedPanelHeightForKeyboardOverlap:overlap];
    NSTimeInterval duration = [notification.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    UIViewAnimationOptions options = [notification.userInfo[UIKeyboardAnimationCurveUserInfoKey] integerValue] << 16;
    [UIView animateWithDuration:duration delay:0 options:options animations:^{ [self.superview layoutIfNeeded]; [self scrollToBottomAnimated:NO]; } completion:nil];
}

- (void)scrollToBottomAnimated:(BOOL)animated {
    // Scroll only to a row the table currently knows about: polls land
    // while the bar is collapsed and update messages without a reload, so
    // the newest message can be past the table's row count — and
    // scrollToRowAtIndexPath: throws for a row the table does not have.
    NSInteger rows = [self.table numberOfRowsInSection:0];
    if (rows == 0) return;
    NSInteger row = MIN((NSInteger)self.messages.count, rows - 1);
    [self.table scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:row inSection:0] atScrollPosition:UITableViewScrollPositionBottom animated:animated];
}

- (void)request:(NSDictionary *)body completion:(void (^)(NSDictionary *, NSString *))completion {
    [[EZAuthManager shared] getValidAccessToken:^(NSString *token, NSError *error) {
        if (!token.length) { if (completion) completion(nil, NSLocalizedString(@"BRSlot.Lounge.SignIn", nil)); return; }
        NSURL *url = [NSURL URLWithString:[EZSupabaseURL stringByAppendingString:@"/functions/v1/br-slot-social"]]; NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url]; request.HTTPMethod = @"POST"; request.timeoutInterval = 20; [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"]; [request setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"]; request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *networkError) { id rawJSON = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil; NSDictionary *json = [rawJSON isKindOfClass:NSDictionary.class] ? rawJSON : nil; NSString *message = networkError.localizedDescription ?: BRChatString(json[@"error"]); NSHTTPURLResponse *httpResponse = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil; if (!message.length && httpResponse && (httpResponse.statusCode < 200 || httpResponse.statusCode >= 300)) { message = [NSString stringWithFormat:NSLocalizedString(@"BRSlotChatBar.RequestFailedHttpLd", nil), (long)httpResponse.statusCode]; } dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(json, message); }); }] resume];
    }];
}

- (void)refresh { if (self.loading || !self.started) return; self.loading = YES; [self request:@{ @"action": @"room_state", @"room_id": self.roomID } completion:^(NSDictionary *json, NSString *error) { self.loading = NO; if (error || !json) { self.presenceLabel.text = NSLocalizedString(@"BRSlotChatBar.LoungeReconnecting", nil); self.presenceLabel.textColor = UIColor.systemOrangeColor; if (!self.messages.count) self.latestLabel.text = NSLocalizedString(@"BRSlotChatBar.LoungeReconnecting", nil); return; } NSDictionary *profile = [json[@"profile"] isKindOfClass:NSDictionary.class] ? json[@"profile"] : nil; self.hasProfile = profile != nil; self.profileName = BRChatString(profile[@"display_name"]); self.profileStatus = BRChatString(profile[@"status"]); self.musicEnabled = BRChatBool(profile[@"music_enabled"]); NSString *stateAvatarURL = BRChatString(profile[@"avatar_url"]); if (![BRChatAvatarIdentity(stateAvatarURL) isEqualToString:BRChatAvatarIdentity(self.profileAvatarURL)]) { self.profileAvatarURL = stateAvatarURL; [NSNotificationCenter.defaultCenter postNotificationName:BRSlotProfileDidUpdateNotification object:self]; } NSInteger active = BRChatInteger(json[@"active_players"]); self.presenceLabel.text = [NSString stringWithFormat:NSLocalizedString(@"BRSlotChatBar.LdPlayerInTheLounge", nil), (long)active, active == 1 ? @"" : @"s"]; self.presenceLabel.textColor = [UIColor colorWithRed:.55 green:1 blue:.72 alpha:1]; BOOL nearBottom = YES; if (self.expanded && self.messages.count) { CGFloat distance = self.table.contentSize.height - (self.table.contentOffset.y + self.table.bounds.size.height); nearBottom = distance < 90; } self.messages = [json[@"messages"] isKindOfClass:NSArray.class] ? json[@"messages"] : @[]; [self updateLatestLine]; if (self.expanded) { [self.table reloadData]; if (nearBottom || self.justSent) [self scrollToBottomAnimated:NO]; if (!self.hasProfile) [self offerProfileSetup]; } self.justSent = NO; }]; }

- (void)updateLatestLine {
    NSDictionary *message = self.messages.lastObject;
    if (![message isKindOfClass:NSDictionary.class]) { self.latestLabel.text = self.presenceLabel.text; return; }
    NSString *name = BRChatString(message[@"display_name"]) ?: NSLocalizedString(@"BRSlot.Lounge.PlayerFallback", nil);
    NSString *body = BRChatString(message[@"body"]) ?: @"";
    if ([BRChatString(message[@"kind"]) isEqualToString:@"big_win"]) self.latestLabel.text = [NSString stringWithFormat:@"🏆 %@", BRChatBigWinText(message)];
    else if (BRChatBool(message[@"is_house_host"])) self.latestLabel.text = [NSString stringWithFormat:@"🎰 %@: %@", name, body];
    else self.latestLabel.text = [NSString stringWithFormat:@"%@: %@", name, body];
}

- (void)dismissComposerKeyboard { [self.composer resignFirstResponder]; }

- (void)send { NSString *message = self.composer.text; if (!message.length) return; if (!self.hasProfile) { [self offerProfileSetup]; return; } self.composer.text = @""; [self request:@{ @"action": @"send", @"room_id": self.roomID, @"message": message } completion:^(NSDictionary *json, NSString *error) { if (error) { self.composer.text = message; return; } self.justSent = YES; if ([self.roomID hasPrefix:@"bj:"]) [[NSNotificationCenter defaultCenter] postNotificationName:@"BRSlotChatMessageSentNotification" object:self.roomID]; [self refresh]; }]; }
- (void)requestLiveHostTurn { if ([self.roomID hasPrefix:@"bj:"]) return; if (self.loading || !self.started || self.hostViewController.presentedViewController) return; [self request:@{ @"action": @"host_turn", @"room_id": self.roomID } completion:^(NSDictionary *json, NSString *error) { if (!error && BRChatBool(json[@"posted"])) [self refresh]; }]; }
- (BOOL)textFieldShouldReturn:(UITextField *)textField { [self send]; return NO; }

- (void)offerProfileSetup { // No static "showing" flag: a swipe-dismissed sheet never ran the selection block, so the flag stuck and the prompt never appeared again. The presented controller is the guard — it clears itself on any dismissal.
    if (!self.hostViewController || self.hostViewController.presentedViewController) return; BRSlotChatPromptController *sheet = [BRSlotChatPromptController new]; sheet.promptTitle = NSLocalizedString(@"BRSlotChatBar.JoinTheLounge", nil); sheet.promptBody = NSLocalizedString(@"BRSlotChatBar.ChooseAPublicDisplayNameYour", nil); sheet.initialText = @""; sheet.actions = @[NSLocalizedString(@"BRSlotChatBar.SaveProfile", nil), NSLocalizedString(@"BRSlotChatBar.NotNow", nil)]; sheet.selection = ^(NSInteger action, NSString *text) { if (action == 0) [self saveProfileName:text music:NO]; };
    // The sheet's card only shifts when the keyboard rises after it appears — if the chat keyboard is already up, the card opens unshifted with its buttons behind the keyboard, so drop the keyboard first.
    [self dismissComposerKeyboard]; [self.hostViewController presentViewController:sheet animated:YES completion:nil]; }
- (void)editProfile { if (!self.hostViewController) return; BRSlotChatPromptController *sheet = [BRSlotChatPromptController new]; sheet.promptTitle = NSLocalizedString(@"BRSlotChatBar.YourLoungeProfile", nil); sheet.promptBody = NSLocalizedString(@"BRSlotChatBar.YourProfileIsShownOnlyIn", nil); sheet.initialText = self.profileName ?: @""; sheet.initialStatus = self.profileStatus ?: @""; sheet.avatarImage = self.pendingAvatar; sheet.avatarURLString = self.pendingAvatar ? nil : self.profileAvatarURL; sheet.actions = @[NSLocalizedString(@"BRSlotChatBar.ChoosePhoto", nil), NSLocalizedString(@"BRSlotChatBar.SaveProfile", nil), NSLocalizedString(@"BRSlotChatBar.Cancel", nil)]; __weak typeof(self) weakSelf = self; sheet.selectionWithStatus = ^(NSInteger action, NSString *text, NSString *status) { __strong typeof(weakSelf) self = weakSelf; if (!self) return; NSString *name = text.length ? text : (self.profileName ?: NSLocalizedString(@"BRSlotChatBar.Player", nil)); if (action == 0) { UIImagePickerController *picker = [UIImagePickerController new]; picker.sourceType = UIImagePickerControllerSourceTypePhotoLibrary; picker.delegate = self; [self.hostViewController presentViewController:picker animated:YES completion:nil]; } else if (action == 1) { [self saveProfileName:name status:status music:self.musicEnabled]; } };
// Same as the join prompt above: the card only shifts on a keyboard that rises after it appears, so an already-up chat keyboard would leave it sitting low with its buttons behind the keyboard.
[self dismissComposerKeyboard]; [self.hostViewController presentViewController:sheet animated:YES completion:nil]; }
- (void)imagePickerController:(UIImagePickerController *)picker didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey,id> *)info { self.pendingAvatar = info[UIImagePickerControllerOriginalImage]; [picker dismissViewControllerAnimated:YES completion:^{ [self editProfile]; }]; }
- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker { [picker dismissViewControllerAnimated:YES completion:nil]; }
- (void)saveProfileName:(NSString *)name music:(BOOL)music { [self saveProfileName:name status:nil music:music]; }
- (void)saveProfileName:(NSString *)name status:(NSString *)status music:(BOOL)music { // A too-short name used to return silently, so the setup sheet was re-offered on every 6s poll until the user typed 2+ characters or tapped Not Now. Fall back to "Player" like the edit-profile path already does.
    if (name.length < 2) name = NSLocalizedString(@"BRSlotChatBar.Player", nil); NSMutableDictionary *body = [@{ @"action": @"save_profile", @"display_name": name, @"music_enabled": @(music) } mutableCopy]; if (status) body[@"status"] = status; UIImage *avatar = BRChatScaledAvatar(self.pendingAvatar); NSData *image = avatar ? UIImageJPEGRepresentation(avatar, .78) : nil; if (image.length) body[@"avatar_b64"] = [image base64EncodedStringWithOptions:0]; [self request:body completion:^(NSDictionary *json, NSString *error) { if (!error) { self.pendingAvatar = nil; self.hasProfile = YES; NSDictionary *profile = [json[@"profile"] isKindOfClass:NSDictionary.class] ? json[@"profile"] : nil; if (profile) { self.profileName = BRChatString(profile[@"display_name"]); self.profileStatus = BRChatString(profile[@"status"]); NSString *savedAvatarURL = BRChatString(profile[@"avatar_url"]); if (![BRChatAvatarIdentity(savedAvatarURL) isEqualToString:BRChatAvatarIdentity(self.profileAvatarURL)]) self.profileAvatarURL = savedAvatarURL; [NSNotificationCenter.defaultCenter postNotificationName:BRSlotProfileDidUpdateNotification object:self]; } [self refresh]; } }]; }

- (void)showLeaderboard {
    if (!self.hostViewController) return;
    // The sheet opens on the tap, not after the server answers: present
    // the waiting state first, fetch behind it, and reveal the board only
    // once it and every avatar on it are fully loaded.
    UIViewController *sheet = [self presentLeaderboardShell];
    __weak UIViewController *weakSheet = sheet;
    [self request:@{ @"action": @"leaderboard" } completion:^(NSDictionary *json, NSString *error) {
        UIViewController *liveSheet = weakSheet;
        if (!liveSheet || !liveSheet.presentingViewController) return;
        NSDictionary *board = [json[@"leaderboard"] isKindOfClass:NSDictionary.class] ? json[@"leaderboard"] : nil;
        if (error || !board) { [self showLeaderboardErrorInSheet:liveSheet]; return; }
        NSMutableSet<NSString *> *urls = [NSMutableSet set];
        for (NSString *sectionKey in @[@"daily_winnings", @"biggest_hits", @"all_time_winnings", @"top_chips", @"most_liked", @"top_givers", @"blackjack", @"blackjack_hands", @"blackjack_coins", @"roulette_spins", @"roulette_wins", @"roulette_biggest"]) {
            NSArray *entries = [board[sectionKey] isKindOfClass:NSArray.class] ? board[sectionKey] : @[];
            for (NSDictionary *entry in entries) {
                NSString *avatarURL = BRChatString(BRChatDictionary(entry)[@"avatar_url"]);
                if (avatarURL.length) [urls addObject:avatarURL];
            }
        }
        if (!urls.count) { [self populateLeaderboardSheet:liveSheet board:board avatars:@{}]; return; }
        NSMutableDictionary<NSString *, UIImage *> *avatars = [NSMutableDictionary dictionary];
        __block NSUInteger remaining = urls.count;
        for (NSString *avatarURL in urls) {
            [BRSlotChatBar loadAvatarThumbnailForURL:avatarURL points:76 completion:^(UIImage *image) {
                if (image) avatars[avatarURL] = image;
                remaining -= 1;
                if (remaining == 0 && weakSheet.presentingViewController) [self populateLeaderboardSheet:weakSheet board:board avatars:avatars];
            }];
        }
    }];
}

- (UIViewController *)presentLeaderboardShell {
    UIViewController *sheet = [UIViewController new];
    sheet.view.backgroundColor = [UIColor colorWithRed:.055 green:.02 blue:.12 alpha:1];
    sheet.modalPresentationStyle = UIModalPresentationPageSheet;
    sheet.sheetPresentationController.detents = @[[UISheetPresentationControllerDetent largeDetent]];
    sheet.sheetPresentationController.prefersGrabberVisible = YES;

    // The waiting card: a trophy podium over the three game scenes, all
    // code-drawn (SF Symbols + shapes) so it renders the instant the
    // sheet opens — no asset loads between the tap and the card.
    UIView *waiting = [UIView new];
    waiting.translatesAutoresizingMaskIntoConstraints = NO;
    waiting.layer.cornerRadius = 26;
    waiting.layer.borderWidth = 1;
    waiting.layer.borderColor = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:.35].CGColor;
    waiting.layer.shadowColor = UIColor.blackColor.CGColor;
    waiting.layer.shadowOpacity = .45;
    waiting.layer.shadowRadius = 24;
    waiting.layer.shadowOffset = CGSizeMake(0, 10);
    waiting.backgroundColor = [UIColor colorWithRed:.11 green:.05 blue:.24 alpha:1];
    [sheet.view addSubview:waiting];

    UIColor *gold = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1];
    UIImageView *(^trophy)(CGFloat, UIColor *) = ^UIImageView *(CGFloat points, UIColor *tint) {
        UIImageSymbolConfiguration *config =
            [UIImageSymbolConfiguration configurationWithPointSize:points weight:UIImageSymbolWeightSemibold];
        UIImageView *view = [[UIImageView alloc] initWithImage:
            [UIImage systemImageNamed:@"trophy.fill" withConfiguration:config]];
        view.tintColor = tint;
        view.contentMode = UIViewContentModeScaleAspectFit;
        view.translatesAutoresizingMaskIntoConstraints = NO;
        return view;
    };
    UIImageView *silverTrophy = trophy(38, [UIColor colorWithRed:.75 green:.79 blue:.86 alpha:1]);
    UIImageView *goldTrophy = trophy(62, gold);
    UIImageView *bronzeTrophy = trophy(38, [UIColor colorWithRed:.82 green:.54 blue:.31 alpha:1]);
    [waiting addSubview:silverTrophy];
    [waiting addSubview:goldTrophy];
    [waiting addSubview:bronzeTrophy];
    // A slow pulse on the gold trophy so the card feels alive while it waits.
    [UIView animateWithDuration:1.1 delay:0
                        options:UIViewAnimationOptionAutoreverse | UIViewAnimationOptionRepeat |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:^{ goldTrophy.transform = CGAffineTransformMakeScale(1.07, 1.07); }
                     completion:nil];

    UIView *(^podium)(NSString *, CGFloat) = ^UIView *(NSString *place, CGFloat height) {
        UIView *block = [UIView new];
        block.backgroundColor = [UIColor colorWithWhite:1 alpha:.10];
        block.layer.cornerRadius = 6;
        block.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner;
        block.translatesAutoresizingMaskIntoConstraints = NO;
        [block.heightAnchor constraintEqualToConstant:height].active = YES;
        UILabel *number = [UILabel new];
        number.text = place;
        number.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBlack];
        number.textColor = [UIColor colorWithWhite:1 alpha:.55];
        number.translatesAutoresizingMaskIntoConstraints = NO;
        [block addSubview:number];
        [NSLayoutConstraint activateConstraints:@[
            [number.centerXAnchor constraintEqualToAnchor:block.centerXAnchor],
            [number.topAnchor constraintEqualToAnchor:block.topAnchor constant:3]]];
        return block;
    };
    UIView *silverBlock = podium(@"2", 26);
    UIView *goldBlock = podium(@"1", 40);
    UIView *bronzeBlock = podium(@"3", 18);
    [waiting addSubview:silverBlock];
    [waiting addSubview:goldBlock];
    [waiting addSubview:bronzeBlock];

    // Three mini scenes: slot machine, card table, roulette wheel.
    UIView *(^tile)(UIColor *) = ^UIView *(UIColor *fill) {
        UIView *view = [UIView new];
        view.backgroundColor = fill;
        view.layer.cornerRadius = 12;
        view.layer.borderWidth = 1;
        view.layer.borderColor = [UIColor colorWithWhite:1 alpha:.16].CGColor;
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [view.heightAnchor constraintEqualToConstant:58].active = YES;
        return view;
    };
    UILabel *(^glyph)(NSString *, CGFloat, UIColor *) = ^UILabel *(NSString *text, CGFloat size, UIColor *color) {
        UILabel *label = [UILabel new];
        label.text = text;
        label.font = [UIFont systemFontOfSize:size weight:UIFontWeightBlack];
        label.textColor = color;
        label.textAlignment = NSTextAlignmentCenter;
        label.translatesAutoresizingMaskIntoConstraints = NO;
        return label;
    };

    UIView *slotTile = tile([UIColor colorWithRed:.10 green:.06 blue:.24 alpha:1]);
    NSArray<NSString *> *reelGlyphs = @[@"7", @"★", @"◆"];
    NSArray<UIColor *> *reelColors = @[UIColor.systemRedColor, gold,
                                       [UIColor colorWithRed:.62 green:.45 blue:1 alpha:1]];
    UIView *previousReel = nil;
    for (NSUInteger i = 0; i < reelGlyphs.count; i++) {
        UIView *reel = [UIView new];
        reel.backgroundColor = [UIColor colorWithWhite:1 alpha:.92];
        reel.layer.cornerRadius = 5;
        reel.translatesAutoresizingMaskIntoConstraints = NO;
        [slotTile addSubview:reel];
        UILabel *mark = glyph(reelGlyphs[i], 15, reelColors[i]);
        [reel addSubview:mark];
        [NSLayoutConstraint activateConstraints:@[
            [reel.widthAnchor constraintEqualToConstant:17],
            [reel.heightAnchor constraintEqualToConstant:26],
            [reel.centerYAnchor constraintEqualToAnchor:slotTile.centerYAnchor],
            previousReel
                ? [reel.leadingAnchor constraintEqualToAnchor:previousReel.trailingAnchor constant:4]
                : [reel.leadingAnchor constraintEqualToAnchor:slotTile.leadingAnchor constant:9],
            [mark.centerXAnchor constraintEqualToAnchor:reel.centerXAnchor],
            [mark.centerYAnchor constraintEqualToAnchor:reel.centerYAnchor]]];
        previousReel = reel;
    }
    UIView *leverKnob = [UIView new];
    leverKnob.backgroundColor = UIColor.systemRedColor;
    leverKnob.layer.cornerRadius = 5;
    leverKnob.translatesAutoresizingMaskIntoConstraints = NO;
    [slotTile addSubview:leverKnob];
    [NSLayoutConstraint activateConstraints:@[
        [leverKnob.widthAnchor constraintEqualToConstant:10],
        [leverKnob.heightAnchor constraintEqualToConstant:10],
        [leverKnob.trailingAnchor constraintEqualToAnchor:slotTile.trailingAnchor constant:-6],
        [leverKnob.topAnchor constraintEqualToAnchor:slotTile.topAnchor constant:9]]];

    UIView *tableTile = tile([UIColor colorWithRed:.03 green:.30 blue:.17 alpha:1]);
    UILabel *spade = glyph(@"♠", 24, UIColor.whiteColor);
    UILabel *heart = glyph(@"♥", 24, [UIColor colorWithRed:1 green:.45 blue:.45 alpha:1]);
    UIView *chip = [UIView new];
    chip.backgroundColor = gold;
    chip.layer.cornerRadius = 8;
    chip.layer.borderWidth = 2;
    chip.layer.borderColor = [UIColor colorWithWhite:1 alpha:.75].CGColor;
    chip.translatesAutoresizingMaskIntoConstraints = NO;
    [tableTile addSubview:spade];
    [tableTile addSubview:heart];
    [tableTile addSubview:chip];
    [NSLayoutConstraint activateConstraints:@[
        [spade.leadingAnchor constraintEqualToAnchor:tableTile.leadingAnchor constant:10],
        [spade.centerYAnchor constraintEqualToAnchor:tableTile.centerYAnchor],
        [heart.leadingAnchor constraintEqualToAnchor:spade.trailingAnchor constant:2],
        [heart.centerYAnchor constraintEqualToAnchor:tableTile.centerYAnchor],
        [chip.widthAnchor constraintEqualToConstant:16],
        [chip.heightAnchor constraintEqualToConstant:16],
        [chip.trailingAnchor constraintEqualToAnchor:tableTile.trailingAnchor constant:-9],
        [chip.centerYAnchor constraintEqualToAnchor:tableTile.centerYAnchor]]];

    UIView *rouletteTile = tile([UIColor colorWithRed:.45 green:.06 blue:.10 alpha:1]);
    UIImageSymbolConfiguration *wheelConfig =
        [UIImageSymbolConfiguration configurationWithPointSize:30 weight:UIImageSymbolWeightSemibold];
    UIImageView *wheel = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@"lifepreserver.fill" withConfiguration:wheelConfig]];
    wheel.tintColor = gold;
    wheel.contentMode = UIViewContentModeScaleAspectFit;
    wheel.translatesAutoresizingMaskIntoConstraints = NO;
    [rouletteTile addSubview:wheel];
    [NSLayoutConstraint activateConstraints:@[
        [wheel.centerXAnchor constraintEqualToAnchor:rouletteTile.centerXAnchor],
        [wheel.centerYAnchor constraintEqualToAnchor:rouletteTile.centerYAnchor]]];

    UIStackView *scenes = [[UIStackView alloc] initWithArrangedSubviews:@[slotTile, tableTile, rouletteTile]];
    scenes.axis = UILayoutConstraintAxisHorizontal;
    scenes.spacing = 10;
    scenes.distribution = UIStackViewDistributionFillEqually;
    scenes.translatesAutoresizingMaskIntoConstraints = NO;
    [waiting addSubview:scenes];

    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    spinner.color = gold;
    spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [spinner startAnimating];
    [waiting addSubview:spinner];
    UILabel *label = [UILabel new];
    label.text = NSLocalizedStringWithDefaultValue(@"BRSlot.Lounge.FetchingLeaderboard", nil, NSBundle.mainBundle, @"Fetching latest leaderboard…", nil);
    label.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    label.textColor = [UIColor colorWithWhite:.85 alpha:1];
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 0;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [waiting addSubview:label];

    UILayoutGuide *safe = sheet.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [waiting.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [waiting.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor],
        [waiting.widthAnchor constraintLessThanOrEqualToConstant:340],
        [waiting.leadingAnchor constraintGreaterThanOrEqualToAnchor:safe.leadingAnchor constant:24],
        [waiting.trailingAnchor constraintLessThanOrEqualToAnchor:safe.trailingAnchor constant:-24],

        [goldTrophy.centerXAnchor constraintEqualToAnchor:waiting.centerXAnchor],
        [goldTrophy.topAnchor constraintEqualToAnchor:waiting.topAnchor constant:26],
        [goldTrophy.widthAnchor constraintEqualToConstant:72],
        [goldTrophy.heightAnchor constraintEqualToConstant:62],
        [silverTrophy.trailingAnchor constraintEqualToAnchor:goldTrophy.leadingAnchor constant:-16],
        [silverTrophy.bottomAnchor constraintEqualToAnchor:goldTrophy.bottomAnchor constant:14],
        [silverTrophy.widthAnchor constraintEqualToConstant:46],
        [silverTrophy.heightAnchor constraintEqualToConstant:40],
        [bronzeTrophy.leadingAnchor constraintEqualToAnchor:goldTrophy.trailingAnchor constant:16],
        [bronzeTrophy.bottomAnchor constraintEqualToAnchor:goldTrophy.bottomAnchor constant:22],
        [bronzeTrophy.widthAnchor constraintEqualToConstant:46],
        [bronzeTrophy.heightAnchor constraintEqualToConstant:40],

        [goldBlock.centerXAnchor constraintEqualToAnchor:waiting.centerXAnchor],
        [goldBlock.widthAnchor constraintEqualToConstant:64],
        [goldBlock.topAnchor constraintEqualToAnchor:goldTrophy.bottomAnchor constant:4],
        [silverBlock.trailingAnchor constraintEqualToAnchor:goldBlock.leadingAnchor constant:-6],
        [silverBlock.widthAnchor constraintEqualToConstant:56],
        [silverBlock.bottomAnchor constraintEqualToAnchor:goldBlock.bottomAnchor],
        [bronzeBlock.leadingAnchor constraintEqualToAnchor:goldBlock.trailingAnchor constant:6],
        [bronzeBlock.widthAnchor constraintEqualToConstant:56],
        [bronzeBlock.bottomAnchor constraintEqualToAnchor:goldBlock.bottomAnchor],

        [scenes.leadingAnchor constraintEqualToAnchor:waiting.leadingAnchor constant:20],
        [scenes.trailingAnchor constraintEqualToAnchor:waiting.trailingAnchor constant:-20],
        [scenes.topAnchor constraintEqualToAnchor:goldBlock.bottomAnchor constant:20],

        [spinner.centerXAnchor constraintEqualToAnchor:waiting.centerXAnchor],
        [spinner.topAnchor constraintEqualToAnchor:scenes.bottomAnchor constant:20],
        [label.topAnchor constraintEqualToAnchor:spinner.bottomAnchor constant:12],
        [label.leadingAnchor constraintEqualToAnchor:waiting.leadingAnchor constant:20],
        [label.trailingAnchor constraintEqualToAnchor:waiting.trailingAnchor constant:-20],
        [label.bottomAnchor constraintEqualToAnchor:waiting.bottomAnchor constant:-24]]];
    objc_setAssociatedObject(sheet, @"br_waitingView", waiting, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(sheet, @"br_waitingLabel", label, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(sheet, @"br_waitingSpinner", spinner, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self.hostViewController presentViewController:sheet animated:YES completion:nil];
    return sheet;
}

- (void)showLeaderboardErrorInSheet:(UIViewController *)sheet {
    UIActivityIndicatorView *spinner = objc_getAssociatedObject(sheet, @"br_waitingSpinner");
    [spinner stopAnimating];
    UILabel *label = objc_getAssociatedObject(sheet, @"br_waitingLabel");
    label.text = NSLocalizedStringWithDefaultValue(@"BRSlot.Lounge.LeaderboardError", nil, NSBundle.mainBundle, @"Couldn't load the leaderboard. Check your connection and try again.", nil);
}

- (void)showWinnersBoard { [self showLeaderboard]; }
+ (void)loadAvatarThumbnailForURL:(NSString *)urlString points:(CGFloat)points completion:(void (^)(UIImage *))completion {
    if (!completion) return;
    if (!urlString.length) { completion(nil); return; }
    NSString *key = BRChatAvatarCacheKey(urlString, points);
    UIImage *cached = BRChatCachedAvatar(urlString, points);
    if (cached) { completion(cached); return; }
    NSString *diskPath = BRChatAvatarDiskPathForKey(key);
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) { completion(nil); return; }
    [[[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        UIImage *image = BRChatThumbnailFromData(data, points);
        if (image) {
            [BRChatAvatarCache() setObject:image forKey:key cost:BRChatImageCost(image)];
            NSData *jpeg = UIImageJPEGRepresentation(image, 0.85);
            if (jpeg.length) [jpeg writeToFile:diskPath atomically:YES];
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(image); });
    }] resume];
}
- (void)fetchOwnProfile { [self request:@{ @"action": @"profile" } completion:^(NSDictionary *json, NSString *error) { if (error || !json) return; NSDictionary *profile = [json[@"profile"] isKindOfClass:NSDictionary.class] ? json[@"profile"] : nil; if (!profile) return; self.hasProfile = YES; self.profileName = BRChatString(profile[@"display_name"]); self.profileStatus = BRChatString(profile[@"status"]); self.musicEnabled = BRChatBool(profile[@"music_enabled"]); if ([profile[@"vip_points"] isKindOfClass:NSNumber.class]) { NSInteger vipPoints = BRChatInteger(profile[@"vip_points"]); BOOL pointsChanged = vipPoints != self.profileVipPoints || !self.profileVipPointsLoaded; self.profileVipPoints = vipPoints; self.profileVipPointsLoaded = YES; if (pointsChanged) [NSNotificationCenter.defaultCenter postNotificationName:BRSlotProfileDidUpdateNotification object:self]; } NSString *avatarURL = BRChatString(profile[@"avatar_url"]); if (![BRChatAvatarIdentity(avatarURL) isEqualToString:BRChatAvatarIdentity(self.profileAvatarURL)]) { self.profileAvatarURL = avatarURL; [NSNotificationCenter.defaultCenter postNotificationName:BRSlotProfileDidUpdateNotification object:self]; } }]; }
- (void)showProfileEditor {
    if (self.profileName.length) { [self editProfile]; return; }
    // A bar that never started (the game picker's logic owner) has not seen
    // the saved profile yet; load it once so the editor opens with the
    // current name instead of an empty field.
    [self request:@{ @"action": @"room_state", @"room_id": self.roomID } completion:^(NSDictionary *json, NSString *error) {
        NSDictionary *profile = [json[@"profile"] isKindOfClass:NSDictionary.class] ? json[@"profile"] : nil;
        if (!error && profile) { self.hasProfile = YES; self.profileName = BRChatString(profile[@"display_name"]); self.profileStatus = BRChatString(profile[@"status"]); self.musicEnabled = BRChatBool(profile[@"music_enabled"]); NSString *loadedAvatarURL = BRChatString(profile[@"avatar_url"]); if (![BRChatAvatarIdentity(loadedAvatarURL) isEqualToString:BRChatAvatarIdentity(self.profileAvatarURL)]) { self.profileAvatarURL = loadedAvatarURL; [NSNotificationCenter.defaultCenter postNotificationName:BRSlotProfileDidUpdateNotification object:self]; } }
        [self editProfile];
    }];
}
// Presents a player profile from a leaderboard-shaped row (name,
// avatar_url, status, user_id, plus the stat keys) as a page sheet
// over whatever is on top -- the game with the lounge still expanded,
// or the winners board when opened from there. Dismissing the sheet
// (close button or swipe) returns to exactly that spot: same machine,
// same spin state, nothing popped or reset.
- (void)presentPlayerProfileForRow:(NSDictionary *)row {
    if (![row isKindOfClass:NSDictionary.class]) return;
    UIViewController *presenter = self.hostViewController.presentedViewController ?: self.hostViewController;
    // A profile fetch that lands after a profile was opened
    // another way must not stack a second sheet on it (the
    // presenter IS the profile then), and an alert cannot
    // present a sheet at all.
    if (!presenter ||
        [presenter isKindOfClass:BRSlotPlayerProfileController.class] ||
        [presenter isKindOfClass:UIAlertController.class] ||
        [presenter.presentedViewController isKindOfClass:BRSlotPlayerProfileController.class]) return;
    BRSlotPlayerProfileController *profile = [BRSlotPlayerProfileController new];
    profile.modalPresentationStyle = UIModalPresentationPageSheet;
    profile.sheetPresentationController.detents = @[[UISheetPresentationControllerDetent largeDetent]];
    profile.sheetPresentationController.prefersGrabberVisible = YES;
    NSString *name = BRChatString(row[@"name"]);
    profile.playerName = name.length ? name : NSLocalizedString(@"BRSlot.Lounge.PlayerFallback", nil);
    profile.avatarURLString = BRChatString(row[@"avatar_url"]);
    if (profile.avatarURLString.length) {
        // Leaderboard rows cache avatars at 76pt, chat rows at 34pt;
        // either preload beats the placeholder glyph while the
        // profile's own 280pt load sharpens it.
        profile.avatarImage = BRChatCachedAvatar(profile.avatarURLString, 76) ?: BRChatCachedAvatar(profile.avatarURLString, 34);
    }
    profile.statusText = BRChatString(row[@"status"]);
    profile.stats = row;
    profile.playerID = BRChatString(row[@"user_id"]);
    __weak typeof(self) weakSelf = self;
    profile.likesRequest = ^(NSDictionary *params, void (^completion)(NSDictionary *, NSString *)) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) { if (completion) completion(nil, @""); return; }
        [self request:params completion:completion];
    };
    [presenter presentViewController:profile animated:YES completion:nil];
}
- (void)leaderboardRowTapped:(UITapGestureRecognizer *)tap {
    NSDictionary *row = objc_getAssociatedObject(tap.view, @"br_profileRow");
    [self presentPlayerProfileForRow:row];
}
// Chat avatar tap: fetch the player's full profile row, then present
// it over the game. House hosts have no profile and never reach here
// (their cells carry no tap handler). If the fetch fails, the basic
// profile still opens from what the message itself carries -- name,
// avatar, and user id, which also keeps likes/comments working.
- (void)openPlayerProfileForMessage:(NSDictionary *)message {
    if (![message isKindOfClass:NSDictionary.class] || BRChatBool(message[@"is_house_host"])) return;
    NSString *targetID = BRChatString(message[@"user_id"]);
    if (!targetID.length || !self.hostViewController || self.openingPlayerProfile) return;
    self.openingPlayerProfile = YES;
    [self dismissComposerKeyboard];
    NSMutableDictionary *fallback = [NSMutableDictionary dictionary];
    fallback[@"user_id"] = targetID;
    fallback[@"name"] = BRChatString(message[@"display_name"]) ?: NSLocalizedString(@"BRSlot.Lounge.PlayerFallback", nil);
    NSString *avatarURL = BRChatString(message[@"avatar_url"]);
    if (avatarURL.length) fallback[@"avatar_url"] = avatarURL;
    __weak typeof(self) weakSelf = self;
    [self request:@{ @"action": @"player_profile", @"target_id": targetID } completion:^(NSDictionary *json, NSString *error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        self.openingPlayerProfile = NO;
        NSDictionary *profile = [json[@"profile"] isKindOfClass:NSDictionary.class] ? json[@"profile"] : nil;
        if (error.length || !profile) { [self presentPlayerProfileForRow:fallback]; return; }
        // The fetched row overlays the message data, so a field the
        // server leaves out (or nulls) still shows the name/avatar
        // the player was tapped on.
        NSMutableDictionary *row = [fallback mutableCopy];
        for (NSString *key in profile) {
            id value = profile[key];
            if (value != NSNull.null) row[key] = value;
        }
        [self presentPlayerProfileForRow:row];
    }];
}
- (void)populateLeaderboardSheet:(UIViewController *)sheet board:(NSDictionary *)board avatars:(NSDictionary<NSString *, UIImage *> *)avatars {
    UIView *waiting = objc_getAssociatedObject(sheet, @"br_waitingView");
    [waiting removeFromSuperview];
    UILabel *title = [UILabel new];
    title.text = NSLocalizedString(@"BRSlot.Lounge.WinningsTitle", nil);
    title.font = [UIFont systemFontOfSize:25 weight:UIFontWeightBlack];
    title.textColor = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1];
    title.textAlignment = NSTextAlignmentCenter;
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [sheet.view addSubview:title];
    UILabel *mine = [UILabel new];
    mine.text = [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Lounge.WinningsMine", nil), BRChatNumber(board[@"my_today_total"]), BRChatNumber(board[@"my_best_hit"])];
    if (board[@"my_alltime_total"]) mine.text = [mine.text stringByAppendingFormat:@"\n%@", [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Lounge.WinningsMineAllTime", nil), BRChatNumber(board[@"my_alltime_total"])]];
    mine.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    mine.textColor = UIColor.whiteColor;
    mine.textAlignment = NSTextAlignmentCenter;
    mine.numberOfLines = 0;
    mine.translatesAutoresizingMaskIntoConstraints = NO;
    [sheet.view addSubview:mine];
    UIScrollView *scroll = [UIScrollView new];
    scroll.backgroundColor = [UIColor colorWithWhite:1 alpha:.06];
    scroll.layer.cornerRadius = 16;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [sheet.view addSubview:scroll];
    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 10;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];
    NSString *(^trimmed)(NSString *) = ^NSString *(NSString *value) { return [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]; };
    void (^addHeader)(NSString *) = ^(NSString *key) {
        UILabel *header = [UILabel new];
        header.text = trimmed(NSLocalizedString(key, nil));
        header.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBlack];
        header.textColor = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1];
        [stack addArrangedSubview:header];
    };
    void (^addEmpty)(NSString *) = ^(NSString *key) {
        UILabel *empty = [UILabel new];
        empty.text = trimmed(NSLocalizedString(key, nil));
        empty.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        empty.textColor = [UIColor colorWithWhite:.75 alpha:1];
        empty.numberOfLines = 0;
        [stack addArrangedSubview:empty];
    };
    void (^addRow)(NSDictionary *, NSUInteger, NSString *, NSString *) = ^(NSDictionary *entry, NSUInteger index, NSString *amountKey, NSString *rowKey) {
        NSDictionary *row = BRChatDictionary(entry);
        UIView *line = [UIView new];
        UIImageView *avatar = [UIImageView new];
        avatar.image = [UIImage systemImageNamed:@"person.crop.circle.fill"];
        avatar.tintColor = [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1];
        avatar.contentMode = UIViewContentModeScaleAspectFill;
        avatar.clipsToBounds = YES;
        avatar.layer.cornerRadius = 38;
        avatar.layer.borderWidth = 2;
        avatar.layer.borderColor = [UIColor colorWithRed:1 green:.75 blue:.18 alpha:.62].CGColor;
        avatar.backgroundColor = [UIColor colorWithWhite:1 alpha:.07];
        avatar.translatesAutoresizingMaskIntoConstraints = NO;
        [line addSubview:avatar];
        UILabel *label = [UILabel new];
        label.text = trimmed([NSString stringWithFormat:NSLocalizedString(rowKey, nil), (unsigned long)index + 1, BRChatString(row[@"name"]) ?: NSLocalizedString(@"BRSlot.Lounge.PlayerFallback", nil), BRChatNumber(row[amountKey])]);
        label.font = [UIFont monospacedSystemFontOfSize:17 weight:UIFontWeightSemibold];
        label.textColor = UIColor.whiteColor;
        label.numberOfLines = 0;
        label.translatesAutoresizingMaskIntoConstraints = NO;
        [line addSubview:label];
        // Big rows: a 76pt avatar plus padding makes each entry ~92pt
        // tall, so about 6-7 entries fill the screen and the rest of
        // the board is reached by scrolling, as requested.
        [NSLayoutConstraint activateConstraints:@[
            [avatar.leadingAnchor constraintEqualToAnchor:line.leadingAnchor],
            [avatar.centerYAnchor constraintEqualToAnchor:line.centerYAnchor],
            [avatar.topAnchor constraintGreaterThanOrEqualToAnchor:line.topAnchor constant:8],
            [avatar.bottomAnchor constraintLessThanOrEqualToAnchor:line.bottomAnchor constant:-8],
            [avatar.widthAnchor constraintEqualToConstant:76],
            [avatar.heightAnchor constraintEqualToConstant:76],
            [line.heightAnchor constraintGreaterThanOrEqualToConstant:92],
            [label.leadingAnchor constraintEqualToAnchor:avatar.trailingAnchor constant:14],
            [label.trailingAnchor constraintEqualToAnchor:line.trailingAnchor],
            [label.centerYAnchor constraintEqualToAnchor:line.centerYAnchor]]];
        [stack addArrangedSubview:line];
        NSString *avatarURL = BRChatString(row[@"avatar_url"]);
        line.userInteractionEnabled = YES;
        objc_setAssociatedObject(line, @"br_profileRow", entry, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [line addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(leaderboardRowTapped:)]];
        // Avatars arrive preloaded with the board (see showLeaderboard):
        // a row shows the player's real photo from the first frame, or the
        // default glyph as its settled state — nothing swaps in later.
        UIImage *preloaded = avatarURL.length ? avatars[avatarURL] : nil;
        if (preloaded) { avatar.image = preloaded; avatar.tintColor = nil; }
    };
    void (^addSection)(NSString *, NSArray *, NSString *, NSString *, NSString *) = ^(NSString *headerKey, NSArray *entries, NSString *amountKey, NSString *emptyKey, NSString *rowKey) {
        if (stack.arrangedSubviews.count) {
            UIView *spacer = [UIView new];
            spacer.translatesAutoresizingMaskIntoConstraints = NO;
            [spacer.heightAnchor constraintEqualToConstant:10].active = YES;
            [stack addArrangedSubview:spacer];
        }
        addHeader(headerKey);
        NSArray *rows = [entries isKindOfClass:NSArray.class] ? entries : @[];
        if (!rows.count) { addEmpty(emptyKey); return; }
        [rows enumerateObjectsUsingBlock:^(NSDictionary *entry, NSUInteger i, BOOL *stop) { addRow(entry, i, amountKey, rowKey); }];
    };
    addSection(@"BRSlot.Lounge.WinningsTopTotals", board[@"daily_winnings"], @"total", @"BRSlot.Lounge.WinningsNoWins", @"BRSlot.Lounge.WinningsRow");
    addSection(@"BRSlot.Lounge.WinningsBiggestHits", board[@"biggest_hits"], @"payout", @"BRSlot.Lounge.WinningsNoHits", @"BRSlot.Lounge.WinningsRow");
    addSection(@"BRSlot.Lounge.WinningsAllTime", board[@"all_time_winnings"], @"total", @"BRSlot.Lounge.WinningsNoAllTime", @"BRSlot.Lounge.WinningsRow");
    NSArray *chips = [board[@"top_chips"] isKindOfClass:NSArray.class] ? board[@"top_chips"] : @[];
    if (chips.count > 5) chips = [chips subarrayWithRange:NSMakeRange(0, 5)];
    addSection(@"BRSlot.Lounge.WinningsMostChips", chips, @"balance", @"BRSlot.Lounge.WinningsNoChips", @"BRSlot.Lounge.WinningsRow");
    addSection(@"BRSlot.Lounge.LikesMostLiked", board[@"most_liked"], @"likes_received", @"BRSlot.Lounge.LikesNone", @"BRSlot.Lounge.LikesRow");
    addSection(@"BRSlot.Lounge.LikesTopGivers", board[@"top_givers"], @"likes_given", @"BRSlot.Lounge.LikesNone", @"BRSlot.Lounge.LikesRow");
    addSection(@"BRSlot.Lounge.BlackjackTop", board[@"blackjack"], @"bj_won", @"BRSlot.Lounge.BlackjackNone", @"BRSlot.Lounge.BoardRowCount");
    addSection(@"BRSlot.Lounge.BlackjackHandsTop", board[@"blackjack_hands"], @"bj_hands", @"BRSlot.Lounge.BlackjackNone", @"BRSlot.Lounge.BoardRowCount");
    addSection(@"BRSlot.Lounge.BlackjackCoinsTop", board[@"blackjack_coins"], @"bj_total_won", @"BRSlot.Lounge.BlackjackNone", @"BRSlot.Lounge.WinningsRow");
    addSection(@"BRSlot.Lounge.RouletteSpinsTop", board[@"roulette_spins"], @"rl_spins", @"BRSlot.Lounge.RouletteNone", @"BRSlot.Lounge.BoardRowCount");
    addSection(@"BRSlot.Lounge.RouletteWinsTop", board[@"roulette_wins"], @"rl_wins", @"BRSlot.Lounge.RouletteNone", @"BRSlot.Lounge.BoardRowCount");
    addSection(@"BRSlot.Lounge.RouletteBiggestTop", board[@"roulette_biggest"], @"rl_best", @"BRSlot.Lounge.RouletteNone", @"BRSlot.Lounge.WinningsRow");
    UILabel *footer = [UILabel new];
    footer.text = trimmed(NSLocalizedString(@"BRSlot.Lounge.WinningsFooter", nil));
    footer.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    footer.textColor = [UIColor colorWithWhite:.6 alpha:1];
    footer.textAlignment = NSTextAlignmentCenter;
    footer.numberOfLines = 0;
    [stack addArrangedSubview:footer];
    UILayoutGuide *safe = sheet.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [title.topAnchor constraintEqualToAnchor:safe.topAnchor constant:28],
        [title.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20],
        [title.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20],
        [mine.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:8],
        [mine.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [mine.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:mine.bottomAnchor constant:20],
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:18],
        [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-18],
        [scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-18],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:14],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:14],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-14],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-14],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-28]]];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return self.messages.count + 1; }
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.row == 0) { UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil]; cell.selectionStyle = UITableViewCellSelectionStyleNone; cell.backgroundColor = [UIColor colorWithRed:.30 green:.08 blue:.42 alpha:.55]; BOOL blackjackRoom = [self.roomID hasPrefix:@"bj:"]; cell.textLabel.text = blackjackRoom ? NSLocalizedString(@"BRSlotChatBar.LuckyLouYourDealer", nil) : NSLocalizedString(@"BRSlotChatBar.CherryQueenLiveHouseHost", nil); cell.textLabel.textColor = [UIColor colorWithRed:1 green:.79 blue:.25 alpha:1]; cell.textLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBlack]; cell.detailTextLabel.text = blackjackRoom ? NSLocalizedString(@"BRSlotChatBar.YourAiDealerChatWithThe", nil) : NSLocalizedString(@"BRSlotChatBar.ARoomCharacterWhoKeepsThe", nil); cell.detailTextLabel.textColor = [UIColor colorWithWhite:.78 alpha:1]; cell.textLabel.numberOfLines = 0; cell.textLabel.lineBreakMode = NSLineBreakByWordWrapping; cell.detailTextLabel.numberOfLines = 0; return cell; }
    NSDictionary *message = BRChatDictionary(self.messages[indexPath.row - 1]);
    BRChatMessageCell *cell = [tableView dequeueReusableCellWithIdentifier:@"BRChatMessage" forIndexPath:indexPath];
    BOOL mine = BRChatBool(message[@"is_mine"]);
    BOOL host = BRChatBool(message[@"is_house_host"]);
    BOOL bigWin = [BRChatString(message[@"kind"]) isEqualToString:@"big_win"];
    cell.backgroundColor = bigWin ? [UIColor colorWithRed:.45 green:.32 blue:.05 alpha:.55] : (host ? [UIColor colorWithRed:.30 green:.08 blue:.42 alpha:.55] : (mine ? [UIColor colorWithRed:.22 green:.10 blue:.39 alpha:.65] : [UIColor colorWithWhite:1 alpha:.055]));
    NSString *displayName = BRChatString(message[@"display_name"]) ?: (host ? ([self.roomID hasPrefix:@"bj:"] ? NSLocalizedString(@"BRSlotChatBar.LuckyLou", nil) : NSLocalizedString(@"BRSlotChatBar.CherryQueen", nil)) : NSLocalizedString(@"BRSlotChatBar.Player", nil));
    cell.nameLabel.text = bigWin ? BRChatBigWinText(message) : (host ? [NSString stringWithFormat:([self.roomID hasPrefix:@"bj:"] ? NSLocalizedString(@"BRSlotChatBar.Dealer", nil) : NSLocalizedString(@"BRSlotChatBar.LiveHouseHost", nil)), displayName] : displayName);
    cell.nameLabel.textColor = (mine || host || bigWin) ? [UIColor colorWithRed:1 green:.78 blue:.2 alpha:1] : UIColor.whiteColor;
    cell.nameLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBlack];
    cell.bodyLabel.text = bigWin ? @"" : (BRChatString(message[@"body"]) ?: @"");
    // Avatar tap -> that player's profile sheet. Only real players
    // are tappable: house hosts have no profile, and a message with
    // no user_id has nobody to fetch. Big-win rows carry the winner's
    // user_id, so their avatar taps through like any other player's.
    // The handler reads the cell's current message at tap time, and
    // both are rewritten here on every row, so reuse cannot open the
    // wrong player.
    BOOL avatarTappable = !host && BRChatString(message[@"user_id"]).length > 0;
    cell.avatarView.userInteractionEnabled = avatarTappable;
    cell.initialLabel.userInteractionEnabled = avatarTappable;
    // One VoiceOver element for the pair: the avatar frame, labelled
    // with the player's name (the initial label is its visual stand-in
    // when there is no photo, not a second element).
    cell.avatarView.isAccessibilityElement = avatarTappable;
    cell.initialLabel.isAccessibilityElement = NO;
    cell.avatarView.accessibilityLabel = avatarTappable ? displayName : nil;
    cell.avatarView.accessibilityTraits = avatarTappable ? UIAccessibilityTraitButton : UIAccessibilityTraitNone;
    if (avatarTappable) {
        cell.message = message;
        __weak typeof(self) weakSelf = self;
        cell.avatarTapHandler = ^(NSDictionary *tappedMessage) { [weakSelf openPlayerProfileForMessage:tappedMessage]; };
    } else {
        cell.message = nil;
        cell.avatarTapHandler = nil;
    }
    // Avatar: same player as this cell last showed -> keep the image,
    // no reset. Known face -> cached image synchronously. Only a
    // genuinely new face starts from the placeholder, and its load
    // is generation-checked so scrolling can't paint a stale face.
    NSString *avatarURL = host ? nil : BRChatString(message[@"avatar_url"]);
    NSString *identity = avatarURL.length ? BRChatAvatarIdentity(avatarURL) : nil;
    cell.loadGeneration++;
    NSUInteger generation = cell.loadGeneration;
    if (identity && [identity isEqualToString:cell.avatarIdentity] && cell.avatarView.image && !cell.avatarIsPlaceholder) {
        cell.initialLabel.hidden = YES;
        // Already showing this player's avatar; leave it untouched.
    } else if (identity && BRChatCachedAvatar(avatarURL, 34)) {
        cell.avatarIdentity = identity;
        cell.avatarIsPlaceholder = NO;
        cell.avatarView.image = BRChatCachedAvatar(avatarURL, 34);
        cell.avatarView.tintColor = nil;
        cell.initialLabel.hidden = YES;
    } else {
        cell.avatarIdentity = identity;
        cell.avatarIsPlaceholder = YES;
        // Neutral initial placeholder -- no trophy per row.
        cell.avatarView.image = nil;
        cell.initialLabel.text = displayName.length ? [[displayName substringToIndex:1] uppercaseString] : @"?";
        cell.initialLabel.hidden = NO;
        if (identity) {
            __weak BRChatMessageCell *weakCell = cell;
            [BRSlotChatBar loadAvatarThumbnailForURL:avatarURL points:34 completion:^(UIImage *image) {
                BRChatMessageCell *strongCell = weakCell;
                if (!image || !strongCell) return;
                if (strongCell.loadGeneration != generation) return;
                if (![strongCell.avatarIdentity isEqualToString:identity]) return;
                strongCell.avatarIsPlaceholder = NO;
                strongCell.avatarView.image = image;
                strongCell.avatarView.tintColor = nil;
                strongCell.initialLabel.hidden = YES;
            }];
        }
    }
    return cell;
}
- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath { return indexPath.row == 0 ? 62 : UITableViewAutomaticDimension; }
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath API_AVAILABLE(ios(11.0)) {
    if (indexPath.row == 0) return [UISwipeActionsConfiguration configurationWithActions:@[]];
    NSDictionary *message = BRChatDictionary(self.messages[indexPath.row - 1]);
    if (BRChatBool(message[@"is_house_host"]) || [BRChatString(message[@"kind"]) isEqualToString:@"big_win"]) return [UISwipeActionsConfiguration configurationWithActions:@[]];
    __weak typeof(self) weakSelf = self;
    if (!BRChatBool(message[@"is_mine"])) {
        UIContextualAction *report = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:NSLocalizedString(@"BRSlot.Lounge.Report", nil) handler:^(__unused UIContextualAction *action, __unused UIView *sourceView, void (^completionHandler)(BOOL)) {
            completionHandler(YES);
            [weakSelf promptReportMessage:message];
        }];
        report.backgroundColor = [UIColor colorWithRed:.85 green:.45 blue:.10 alpha:1];
        UISwipeActionsConfiguration *reportConfiguration = [UISwipeActionsConfiguration configurationWithActions:@[report]];
        reportConfiguration.performsFirstActionWithFullSwipe = NO;
        return reportConfiguration;
    }
    UIContextualAction *remove = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:NSLocalizedString(@"BRSlot.Lounge.Delete", nil) handler:^(__unused UIContextualAction *action, __unused UIView *sourceView, void (^completionHandler)(BOOL)) {
        [weakSelf request:@{ @"action": @"delete_own_message", @"room_id": weakSelf.roomID, @"message_id": message[@"id"] } completion:^(__unused NSDictionary *json, NSString *error) { completionHandler(error == nil); if (!error) [weakSelf refresh]; }];
    }];
    remove.backgroundColor = [UIColor colorWithRed:.72 green:.12 blue:.22 alpha:1];
    UISwipeActionsConfiguration *configuration = [UISwipeActionsConfiguration configurationWithActions:@[remove]];
    configuration.performsFirstActionWithFullSwipe = NO;
    return configuration;
}

- (void)promptReportMessage:(NSDictionary *)message {
    UIViewController *host = self.hostViewController;
    if (!host || host.presentedViewController) return;
    if (!BRChatString(message[@"id"]).length) return;
    UIAlertController *reasons = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"BRSlot.Lounge.ReportReasonTitle", nil) message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    NSArray<NSString *> *reasonKeys = @[@"BRSlot.Lounge.ReportReasonSpam", @"BRSlot.Lounge.ReportReasonHarassment", @"BRSlot.Lounge.ReportReasonInappropriate", @"BRSlot.Lounge.ReportReasonOther"];
    for (NSString *key in reasonKeys) {
        NSString *reason = NSLocalizedString(key, nil);
        [reasons addAction:[UIAlertAction actionWithTitle:reason style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
            [weakSelf confirmReportMessage:message reason:reason];
        }]];
    }
    [reasons addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"BRSlot.Lounge.Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    reasons.popoverPresentationController.sourceView = host.view;
    reasons.popoverPresentationController.sourceRect = CGRectMake(host.view.bounds.size.width / 2, host.view.bounds.size.height / 2, 1, 1);
    [host presentViewController:reasons animated:YES completion:nil];
}

- (void)confirmReportMessage:(NSDictionary *)message reason:(NSString *)reason {
    UIViewController *host = self.hostViewController;
    if (!host) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"BRSlot.Lounge.ReportTitle", nil) message:NSLocalizedString(@"BRSlot.Lounge.ReportBody", nil) preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"BRSlot.Lounge.Report", nil) style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *action) {
        [weakSelf submitReportMessage:message reason:reason];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"BRSlot.Lounge.Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    [host presentViewController:alert animated:YES completion:nil];
}

- (void)submitReportMessage:(NSDictionary *)message reason:(NSString *)reason {
    NSString *messageId = BRChatString(message[@"id"]);
    if (!messageId.length) return;
    __weak typeof(self) weakSelf = self;
    [self request:@{ @"action": @"report", @"room_id": self.roomID, @"message_id": messageId, @"reason": reason } completion:^(NSDictionary *json, NSString *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        UIViewController *host = strongSelf.hostViewController;
        if (!host) return;
        if (error) {
            UIAlertController *failed = [UIAlertController alertControllerWithTitle:nil message:NSLocalizedString(@"BRSlot.Lounge.ReportFailed", nil) preferredStyle:UIAlertControllerStyleAlert];
            [failed addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [host presentViewController:failed animated:YES completion:nil];
            return;
        }
        UIAlertController *ack = [UIAlertController alertControllerWithTitle:nil message:NSLocalizedString(@"BRSlot.Lounge.ReportThanks", nil) preferredStyle:UIAlertControllerStyleAlert];
        [host presentViewController:ack animated:YES completion:^{
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [ack dismissViewControllerAnimated:YES completion:nil];
            });
        }];
    }];
}
@end

#pragma mark - Big win celebration

/// Fireworks + coin-volcano celebration for huge wins, shared by every
/// slot machine. All artwork is drawn in code at runtime (no image
/// assets): gold coins for the volcano, stars and sparks for the
/// fireworks. The overlay never takes touches and removes itself.

#pragma mark - Shared slot chrome

/// Floating win celebration: no card, no border, no solid banner — a
/// letterspaced gold title over a huge gradient "You've won N coins!"
/// line that counts up from zero, on a feathered dark scrim so the
/// words stay readable over busy cabinet art, with a soft radial halo
/// and drifting gold sparkles. The amount text itself is the
/// gradient's mask, so the metal runs through the glyphs the way the
/// cabinet art's lettering does. After the count lands the final
/// amount holds, then the view fades itself out.
@interface BRSlotWinCountUpView : UIView
- (instancetype)initWithTitle:(NSString *)title amount:(NSInteger)amount;
- (void)finishAndDismiss;
@end

@implementation BRSlotWinCountUpView {
    UILabel *_titleLabel;
    UILabel *_shadowLabel;
    UILabel *_amountLabel;
    CAGradientLayer *_amountGradient;
    CAEmitterLayer *_sparkles;
    CADisplayLink *_link;
    CFTimeInterval _startTime;
    NSTimeInterval _duration;
    NSInteger _amount;
    NSInteger _lastShownAmount;
    NSNumberFormatter *_formatter;
    BOOL _started;
    BOOL _dismissing;
}

- (instancetype)initWithTitle:(NSString *)title amount:(NSInteger)amount {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    self.backgroundColor = UIColor.clearColor;
    self.opaque = NO;
    self.userInteractionEnabled = NO;
    _amount = MAX(0, amount);
    _lastShownAmount = -1;
    _formatter = [NSNumberFormatter new];
    _formatter.numberStyle = NSNumberFormatterDecimalStyle;

    _titleLabel = [UILabel new];
    _titleLabel.attributedText = [[NSAttributedString alloc] initWithString:title ?: @""
        attributes:@{NSKernAttributeName: @2.0}];
    _titleLabel.font = [UIFont systemFontOfSize:30 weight:UIFontWeightBlack];
    _titleLabel.textColor = [UIColor colorWithRed:1 green:.82 blue:.18 alpha:1];
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    _titleLabel.adjustsFontSizeToFitWidth = YES;
    _titleLabel.minimumScaleFactor = .55;
    _titleLabel.layer.shadowColor = [UIColor colorWithRed:.16 green:.02 blue:.30 alpha:1].CGColor;
    _titleLabel.layer.shadowOpacity = 1;
    _titleLabel.layer.shadowRadius = 7;
    _titleLabel.layer.shadowOffset = CGSizeMake(0, 3);
    [self addSubview:_titleLabel];

    _shadowLabel = [UILabel new];
    _shadowLabel.font = [UIFont systemFontOfSize:42 weight:UIFontWeightBlack];
    _shadowLabel.textColor = [UIColor colorWithRed:.10 green:.01 blue:.22 alpha:.92];
    _shadowLabel.textAlignment = NSTextAlignmentCenter;
    _shadowLabel.adjustsFontSizeToFitWidth = YES;
    _shadowLabel.minimumScaleFactor = .42;
    _shadowLabel.numberOfLines = 2;
    _shadowLabel.layer.shadowColor = UIColor.blackColor.CGColor;
    _shadowLabel.layer.shadowOpacity = .95;
    _shadowLabel.layer.shadowRadius = 9;
    _shadowLabel.layer.shadowOffset = CGSizeMake(0, 4);
    [self addSubview:_shadowLabel];

    _amountLabel = [UILabel new];
    _amountLabel.font = _shadowLabel.font;
    _amountLabel.textColor = UIColor.whiteColor;
    _amountLabel.textAlignment = NSTextAlignmentCenter;
    _amountLabel.adjustsFontSizeToFitWidth = YES;
    _amountLabel.minimumScaleFactor = .42;
    _amountLabel.numberOfLines = 2;

    _amountGradient = [CAGradientLayer layer];
    _amountGradient.colors = @[(id)[UIColor colorWithRed:1 green:.96 blue:.68 alpha:1].CGColor,
                               (id)[UIColor colorWithRed:1 green:.78 blue:.10 alpha:1].CGColor,
                               (id)[UIColor colorWithRed:1 green:.54 blue:.02 alpha:1].CGColor];
    _amountGradient.locations = @[@0, @.55, @1];
    _amountGradient.startPoint = CGPointMake(.5, 0);
    _amountGradient.endPoint = CGPointMake(.5, 1);
    _amountGradient.mask = _amountLabel.layer;
    [self.layer addSublayer:_amountGradient];

    [self setAmountText:0];
    return self;
}

- (void)setAmountText:(NSInteger)value {
    if (value == _lastShownAmount) return;
    _lastShownAmount = value;
    NSString *number = [_formatter stringFromNumber:@(value)] ?: @"0";
    NSString *text = [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Win.YouveWonCoins", nil), number];
    _shadowLabel.text = text;
    _amountLabel.text = text;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = CGRectGetWidth(self.bounds);
    CGFloat h = CGRectGetHeight(self.bounds);
    BOOL compact = h < 112; // landscape band
    // One line in the landscape band: a wrapped second line would be
    // clipped by the band height. The label shrinks to fit instead.
    _titleLabel.numberOfLines = 1;
    _shadowLabel.numberOfLines = compact ? 1 : 2;
    _amountLabel.numberOfLines = _shadowLabel.numberOfLines;
    _titleLabel.font = [UIFont systemFontOfSize:compact ? 23 : 30 weight:UIFontWeightBlack];
    _shadowLabel.font = [UIFont systemFontOfSize:compact ? 33 : 42 weight:UIFontWeightBlack];
    // The gradient copy must match the shadow copy's font exactly, or
    // the two renderings of the same text diverge in size.
    _amountLabel.font = _shadowLabel.font;
    if (_amount > 0) {
        CGFloat titleH = compact ? 30 : 38;
        _titleLabel.frame = CGRectMake(8, compact ? 4 : 6, w - 16, titleH);
        _shadowLabel.frame = CGRectMake(8, titleH + (compact ? 2 : 8), w - 16, h - titleH - (compact ? 8 : 16));
    } else {
        _titleLabel.frame = CGRectMake(8, (h - 44) / 2, w - 16, 44);
        _shadowLabel.frame = CGRectZero;
    }
    _amountGradient.frame = _shadowLabel.frame;
    // The amount label is the gradient layer's mask, so its frame is in
    // the gradient's own coordinate space — origin zero, same size.
    // Giving it the shadow label's frame in view coordinates shifted
    // the gold text down by that frame's origin, doubling the line
    // over the black shadow copy and clipping it at the gradient's
    // bottom edge.
    _amountLabel.frame = CGRectMake(0, 0, CGRectGetWidth(_shadowLabel.frame), CGRectGetHeight(_shadowLabel.frame));
    _sparkles.emitterPosition = CGPointMake(w / 2, CGRectGetHeight(self.bounds) / 2);
    _sparkles.emitterSize = CGSizeMake(w * .8, CGRectGetHeight(self.bounds) * .7);
    [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGPoint centre = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
    // Feathered dark scrim behind the words: an elliptical radial
    // gradient, darkest behind the text and fading to nothing at every
    // edge — readability over the reels without a solid banner, card
    // or border.
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, centre.x, centre.y);
    CGContextScaleCTM(ctx, 1, MAX(.18, CGRectGetHeight(self.bounds) / MAX(1, CGRectGetWidth(self.bounds))));
    CGFloat scrimRadius = CGRectGetWidth(self.bounds) * .52;
    CGGradientRef scrim = CGGradientCreateWithColors(NULL, (__bridge CFArrayRef)@[
        (id)[UIColor colorWithRed:.05 green:0 blue:.14 alpha:.80].CGColor,
        (id)[UIColor colorWithRed:.08 green:0 blue:.20 alpha:.64].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0].CGColor], (CGFloat[]){0, .62, 1});
    CGContextDrawRadialGradient(ctx, scrim, CGPointZero, 0, CGPointZero, scrimRadius, 0);
    CGGradientRelease(scrim);
    CGContextRestoreGState(ctx);
    // Soft gold halo over the scrim — light, not a banner.
    CGFloat radius = MAX(CGRectGetWidth(self.bounds), CGRectGetHeight(self.bounds)) * .55;
    CGGradientRef halo = CGGradientCreateWithColors(NULL, (__bridge CFArrayRef)@[
        (id)[UIColor colorWithRed:1 green:.62 blue:.05 alpha:.34].CGColor,
        (id)[UIColor colorWithRed:1 green:.45 blue:.02 alpha:.14].CGColor,
        (id)[UIColor colorWithRed:1 green:.5 blue:0 alpha:0].CGColor], (CGFloat[]){0, .55, 1});
    CGContextDrawRadialGradient(ctx, halo, centre, 0, centre, radius, 0);
    CGGradientRelease(halo);
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (!self.window) {
        // Leaving the window (overlay removed by an ancestor, not
        // by removing this view itself) must stop the display
        // link and sparkles: the link retains this view, so an
        // off-screen count-up otherwise ticks and holds itself
        // alive until its amount lands.
        [_link invalidate];
        _link = nil;
        _sparkles.birthRate = 0;
        return;
    }
    if (_started) return;
    _started = YES;
    [self startSparkles];
    if (_amount <= 0 || UIAccessibilityIsReduceMotionEnabled()) {
        [self setAmountText:_amount];
        // No count-up tick will stop the sparkles on this path.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(.9 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            self->_sparkles.birthRate = 0;
        });
        [self holdThenFadeOut];
        return;
    }
    _duration = [BRSlotChrome winCountUpDurationForAmount:_amount];
    _startTime = CACurrentMediaTime();
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)holdThenFadeOut {
    // Let the landed amount actually be read before it goes.
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.75 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) self = weakSelf;
        if (!self || !self.superview || self->_dismissing) return;
        [UIView animateWithDuration:.4 animations:^{ self.alpha = 0; } completion:^(__unused BOOL done) {
            [self removeFromSuperview];
        }];
    });
}

- (void)finishAndDismiss {
    if (_dismissing) return;
    _dismissing = YES;
    [_link invalidate];
    _link = nil;
    _sparkles.birthRate = 0;
    [self setAmountText:_amount];
    [self.layer removeAllAnimations];
    self.transform = CGAffineTransformIdentity;
    // Flash the landed total briefly, then go — the next spin is
    // already starting and the count-up must not linger over it.
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) self = weakSelf;
        if (!self || !self.superview) return;
        [UIView animateWithDuration:.18 animations:^{ self.alpha = 0; } completion:^(__unused BOOL done) {
            [self removeFromSuperview];
        }];
    });
}

- (void)tick:(CADisplayLink *)link {
    CGFloat t = MIN(1, (CACurrentMediaTime() - _startTime) / _duration);
    // Mild ease-out: the count ticks steadily instead of dumping most
    // of the amount in the first frames.
    CGFloat eased = 1 - pow(1 - t, 2);
    [self setAmountText:(NSInteger)llround(_amount * eased)];
    if (t < 1) return;
    [_link invalidate];
    _link = nil;
    [self setAmountText:_amount];
    [[[UINotificationFeedbackGenerator alloc] init] notificationOccurred:UINotificationFeedbackTypeSuccess];
    [UIView animateWithDuration:.16 animations:^{
        self.transform = CGAffineTransformMakeScale(1.07, 1.07);
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:.45 delay:0 usingSpringWithDamping:.45 initialSpringVelocity:.4 options:0 animations:^{
            self.transform = CGAffineTransformIdentity;
        } completion:nil];
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(.9 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        self->_sparkles.birthRate = 0;
    });
    [self holdThenFadeOut];
}

- (void)startSparkles {
    if (UIAccessibilityIsReduceMotionEnabled()) return;
    CGSize size = CGSizeMake(12, 12);
    UIImage *star = [[[UIGraphicsImageRenderer alloc] initWithSize:size] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        UIBezierPath *path = [UIBezierPath bezierPath];
        CGFloat cx = 6, cy = 6;
        for (NSInteger i = 0; i < 8; i++) {
            CGFloat r = (i % 2 == 0) ? 5.5 : 1.8;
            CGFloat a = (CGFloat)(-M_PI_2 + i * M_PI / 4);
            CGPoint pt = CGPointMake(cx + r * (CGFloat)cos(a), cy + r * (CGFloat)sin(a));
            if (i == 0) [path moveToPoint:pt]; else [path addLineToPoint:pt];
        }
        [path closePath];
        [[UIColor colorWithRed:1 green:.88 blue:.35 alpha:1] setFill];
        [path fill];
    }];
    _sparkles = [CAEmitterLayer layer];
    _sparkles.emitterShape = kCAEmitterLayerRectangle;
    _sparkles.renderMode = kCAEmitterLayerAdditive;
    CAEmitterCell *cell = [CAEmitterCell emitterCell];
    cell.contents = (id)star.CGImage;
    cell.birthRate = 22;
    cell.lifetime = 1.3;
    cell.lifetimeRange = .5;
    cell.velocity = 34;
    cell.velocityRange = 26;
    cell.emissionRange = (CGFloat)(2 * M_PI);
    cell.yAcceleration = -22;
    cell.scale = .8;
    cell.scaleRange = .5;
    cell.alphaSpeed = -.75;
    cell.spin = 1.6;
    cell.spinRange = 3;
    _sparkles.emitterCells = @[cell];
    [self.layer insertSublayer:_sparkles atIndex:0];
    [self setNeedsLayout];
}

- (void)willMoveToSuperview:(UIView *)newSuperview {
    [super willMoveToSuperview:newSuperview];
    if (!newSuperview) { [_link invalidate]; _link = nil; }
}

- (void)dealloc { [_link invalidate]; }

@end

@implementation BRSlotChrome

+ (CGFloat)winCountUpHeight { return 132; }

+ (NSTimeInterval)winCountUpDurationForAmount:(NSInteger)amount {
    if (amount <= 0) return 0;
    // Fast land on every win: ~0.6s small, ~0.9s at 1,000, capped
    // near a second so the count-up never holds up the next spin.
    // The celebration around it still plays; a SPIN tap finishes it.
    return MIN(1.15, 0.45 + log10((double)amount + 1) * .35);
}

+ (CGRect)winCountUpFrameInView:(UIView *)hostView overView:(UIView *)reelsView {
    CGRect safe = hostView.safeAreaLayoutGuide.layoutFrame;
    BOOL landscape = CGRectGetWidth(hostView.bounds) > CGRectGetHeight(hostView.bounds);
    if (landscape) {
        // Compact band between the widest title/balance rail (148pt)
        // and controls rail (176pt), centred over the reels (a touch
        // above mid-height) on the feathered scrim — never over the
        // rails, and clear of the chat bar.
        CGFloat width = MIN(560, MAX(260, CGRectGetWidth(safe) - 340));
        CGFloat height = 96;
        return CGRectMake(CGRectGetMidX(safe) - 14 - width / 2,
                          MAX(CGRectGetMinY(safe) + 8, CGRectGetMidY(safe) - 10 - height / 2),
                          width, height);
    }
    // Portrait: centred over the reels themselves, on the feathered
    // dark scrim with the deep-purple text shadow — that reads better
    // than floating in the empty space above the buttons, and the
    // scrim keeps the gold text legible over bright symbols.
    CGFloat width = MIN(520, CGRectGetWidth(safe) - 24);
    CGFloat height = [self winCountUpHeight];
    CGRect reels = reelsView ? [reelsView convertRect:reelsView.bounds toView:hostView] : safe;
    CGFloat centreY = CGRectGetMidY(reels);
    centreY = MIN(MAX(centreY, CGRectGetMinY(safe) + height / 2 + 8),
                  CGRectGetMaxY(safe) - height / 2 - 8);
    return CGRectMake(CGRectGetMidX(safe) - width / 2, centreY - height / 2, width, height);
}

+ (UIView *)winCountUpWithTitle:(NSString *)title amount:(NSInteger)amount width:(CGFloat)width {
    BRSlotWinCountUpView *view = [[BRSlotWinCountUpView alloc] initWithTitle:title ?: @"" amount:amount];
    view.frame = CGRectMake(0, 0, width, [self winCountUpHeight]);
    // Stay centred and bottom-anchored if the device rotates mid-win
    // instead of running off the edge it was sized for.
    view.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin;
    return view;
}

+ (UIImage *)brs_gradientImageWithBaseColor:(UIColor *)baseColor highlighted:(BOOL)highlighted {
    CGSize size = CGSizeMake(120, 44);
    CGFloat hue = 0, saturation = 0, brightness = 0, alpha = 1;
    [baseColor getHue:&hue saturation:&saturation brightness:&brightness alpha:&alpha];
    UIColor *top = [UIColor colorWithHue:hue saturation:MAX(0, saturation - .06) brightness:MIN(1, MAX(0, brightness + (highlighted ? -.06 : .20))) alpha:1];
    UIColor *bottom = [UIColor colorWithHue:hue saturation:saturation brightness:MAX(0, brightness - (highlighted ? .20 : .12)) alpha:1];
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat new];
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef c = context.CGContext;
        // Rounded corners are baked into the image so the button's drop
        // shadow follows the same silhouette.
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, size.width, size.height) cornerRadius:13] addClip];
        CGGradientRef gradient = CGGradientCreateWithColors(NULL, (__bridge CFArrayRef)@[(id)top.CGColor, (id)baseColor.CGColor, (id)bottom.CGColor], (CGFloat[]){0, .55, 1});
        CGContextDrawLinearGradient(c, gradient, CGPointMake(0, 0), CGPointMake(0, size.height), 0);
        CGGradientRelease(gradient);
        CGGradientRef gloss = CGGradientCreateWithColors(NULL, (__bridge CFArrayRef)@[(id)[UIColor colorWithWhite:1 alpha:.30].CGColor, (id)[UIColor colorWithWhite:1 alpha:0].CGColor], (CGFloat[]){0, 1});
        CGContextDrawLinearGradient(c, gloss, CGPointMake(0, 0), CGPointMake(0, size.height * .55), 0);
        CGGradientRelease(gloss);
        [[UIColor colorWithWhite:1 alpha:.45] setFill];
        CGContextFillRect(c, CGRectMake(0, 0, size.width, 1));
    }];
}

+ (void)presentWinCountUpInView:(UIView *)hostView overView:(UIView *)reelsView title:(NSString *)title amount:(NSInteger)amount {
    if (!hostView || amount <= 0) return;
    // Finish the outgoing card before its overlay goes: removing the
    // overlay alone never reaches the card inside it, so its display
    // link kept ticking off-screen and fired the end haptic during
    // whatever spin came next.
    UIView *previous = [hostView viewWithTag:0xE2C0];
    for (UIView *subview in [previous.subviews copy]) {
        if ([subview isKindOfClass:[BRSlotWinCountUpView class]]) [(BRSlotWinCountUpView *)subview finishAndDismiss];
    }
    [previous removeFromSuperview];
    UIView *overlay = [[UIView alloc] initWithFrame:hostView.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.userInteractionEnabled = NO;
    overlay.tag = 0xE2C0;
    UIView *card = [self winCountUpWithTitle:title amount:amount width:hostView.bounds.size.width - 32];
    card.frame = [self winCountUpFrameInView:hostView overView:reelsView];
    [overlay addSubview:card];
    [hostView addSubview:overlay];
    card.transform = CGAffineTransformMakeScale(.55, .55); card.alpha = 0;
    [UIView animateWithDuration:.28 delay:0 usingSpringWithDamping:.55 initialSpringVelocity:.8 options:0 animations:^{ card.alpha = 1; card.transform = CGAffineTransformIdentity; } completion:nil];
    NSTimeInterval hold = [self winCountUpDurationForAmount:amount] + 0.75;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(hold * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [UIView animateWithDuration:.3 animations:^{ overlay.alpha = 0; } completion:^(__unused BOOL done) { [overlay removeFromSuperview]; }];
    });
}

+ (void)finishAndDismissWinCountUpInView:(UIView *)hostView {
    if (!hostView) return;
    // The count-up may sit directly in the host (custom overlays on
    // Classic/Penny/Plunder) or inside the tagged presenter overlay;
    // walk the tree and finish every one found.
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:hostView];
    while (stack.count) {
        UIView *view = stack.lastObject;
        [stack removeLastObject];
        if ([view isKindOfClass:[BRSlotWinCountUpView class]]) {
            [(BRSlotWinCountUpView *)view finishAndDismiss];
            continue;
        }
        [stack addObjectsFromArray:view.subviews];
    }
    UIView *overlay = [hostView viewWithTag:0xE2C0];
    if (overlay) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(.43 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [overlay removeFromSuperview];
        });
    }
}

+ (void)applyToButton:(UIButton *)button baseColor:(UIColor *)baseColor {
    if (!button || !baseColor) return;
    UIImage *normal = [[self brs_gradientImageWithBaseColor:baseColor highlighted:NO] resizableImageWithCapInsets:UIEdgeInsetsMake(12, 12, 12, 12) resizingMode:UIImageResizingModeStretch];
    UIImage *pressed = [[self brs_gradientImageWithBaseColor:baseColor highlighted:YES] resizableImageWithCapInsets:UIEdgeInsetsMake(12, 12, 12, 12) resizingMode:UIImageResizingModeStretch];
    [button setBackgroundImage:normal forState:UIControlStateNormal];
    [button setBackgroundImage:pressed forState:UIControlStateHighlighted];
    button.backgroundColor = UIColor.clearColor;
    button.layer.cornerRadius = 13;
    button.layer.borderWidth = 1.5;
    button.layer.borderColor = [UIColor colorWithRed:1 green:.78 blue:.18 alpha:.85].CGColor;
    button.layer.shadowColor = UIColor.blackColor.CGColor;
    button.layer.shadowOpacity = .35;
    button.layer.shadowRadius = 6;
    button.layer.shadowOffset = CGSizeMake(0, 3);
    button.clipsToBounds = NO;
}

@end

@implementation BRSlotCelebration

+ (UIImage *)brs_coinImage {
    static UIImage *image = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        CGSize size = CGSizeMake(30, 30);
        image = [[[UIGraphicsImageRenderer alloc] initWithSize:size] imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull ctx) {
            CGRect bounds = CGRectMake(0, 0, size.width, size.height);
            [[UIColor colorWithRed:0.72 green:0.48 blue:0.04 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:bounds] fill];
            [[UIColor colorWithRed:1.00 green:0.78 blue:0.10 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectInset(bounds, 2.5, 2.5)] fill];
            [[UIColor colorWithRed:1.00 green:0.92 blue:0.50 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectInset(bounds, 6.5, 6.5)] fill];
        }];
    });
    return image;
}

+ (UIImage *)brs_starImage {
    static UIImage *image = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        CGSize size = CGSizeMake(24, 24);
        image = [[[UIGraphicsImageRenderer alloc] initWithSize:size] imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull ctx) {
            UIBezierPath *star = [UIBezierPath bezierPath];
            CGFloat cx = 12, cy = 12, rOuter = 11, rInner = 4.6;
            for (NSInteger i = 0; i < 10; i++) {
                CGFloat r = (i % 2 == 0) ? rOuter : rInner;
                CGFloat a = (CGFloat)(-M_PI_2 + i * M_PI / 5);
                CGPoint pt = CGPointMake(cx + r * (CGFloat)cos(a), cy + r * (CGFloat)sin(a));
                if (i == 0) [star moveToPoint:pt]; else [star addLineToPoint:pt];
            }
            [star closePath];
            [[UIColor colorWithRed:1.00 green:0.85 blue:0.25 alpha:1] setFill];
            [star fill];
        }];
    });
    return image;
}

+ (UIImage *)brs_sparkImage {
    static UIImage *image = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        CGSize size = CGSizeMake(10, 10);
        image = [[[UIGraphicsImageRenderer alloc] initWithSize:size] imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull ctx) {
            [[UIColor whiteColor] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(0, 0, size.width, size.height)] fill];
        }];
    });
    return image;
}

+ (CAEmitterLayer *)brs_fireworkAt:(CGPoint)position {
    CAEmitterLayer *layer = [CAEmitterLayer layer];
    layer.emitterPosition = position;
    layer.emitterShape = kCAEmitterLayerPoint;
    layer.renderMode = kCAEmitterLayerAdditive;
    CAEmitterCell *star = [CAEmitterCell emitterCell];
    star.contents = (id)[self brs_starImage].CGImage;
    star.birthRate = 45;
    star.lifetime = 1.4;
    star.lifetimeRange = 0.4;
    star.velocity = 230;
    star.velocityRange = 90;
    star.emissionRange = (CGFloat)(2 * M_PI);
    star.yAcceleration = 150;
    star.scale = 0.55;
    star.scaleRange = 0.25;
    star.alphaSpeed = -0.7;
    star.spin = 2;
    star.spinRange = 4;
    CAEmitterCell *spark = [CAEmitterCell emitterCell];
    spark.contents = (id)[self brs_sparkImage].CGImage;
    spark.birthRate = 75;
    spark.lifetime = 1.1;
    spark.lifetimeRange = 0.3;
    spark.velocity = 285;
    spark.velocityRange = 120;
    spark.emissionRange = (CGFloat)(2 * M_PI);
    spark.yAcceleration = 170;
    spark.scale = 0.5;
    spark.scaleRange = 0.2;
    spark.alphaSpeed = -0.9;
    spark.color = [UIColor colorWithRed:1.00 green:0.80 blue:0.30 alpha:1].CGColor;
    layer.emitterCells = @[star, spark];
    return layer;
}

+ (CAEmitterLayer *)brs_coinVolcanoAt:(CGPoint)position width:(CGFloat)width mega:(BOOL)mega {
    CAEmitterLayer *layer = [CAEmitterLayer layer];
    layer.emitterPosition = position;
    layer.emitterShape = kCAEmitterLayerLine;
    layer.emitterSize = CGSizeMake(width, 1);
    layer.emitterMode = kCAEmitterLayerOutline;
    CAEmitterCell *coin = [CAEmitterCell emitterCell];
    coin.contents = (id)[self brs_coinImage].CGImage;
    coin.birthRate = mega ? 90 : 65;
    coin.lifetime = 2.6;
    coin.lifetimeRange = 0.5;
    coin.velocity = 560;
    coin.velocityRange = 150;
    coin.emissionLongitude = (CGFloat)(-M_PI_2);
    coin.emissionRange = 0.45;
    coin.yAcceleration = 980;
    coin.spin = 3;
    coin.spinRange = 7;
    coin.scale = 0.8;
    coin.scaleRange = 0.35;
    layer.emitterCells = @[coin];
    return layer;
}

+ (BOOL)celebrateBigWinInView:(UIView *)hostView payout:(NSInteger)payout totalBet:(NSInteger)totalBet {
    if (!hostView || totalBet <= 0 || payout <= 0) return NO;
    if (payout / totalBet < 20) return NO;
    return [self brs_celebrateInView:hostView payout:payout totalBet:totalBet jackpot:NO];
}

/// The one specific win a game calls its jackpot: the rarest line on
/// its paytable, flagged by the server as is_jackpot. Size alone never
/// shows this — the tiered celebration above tops out at MEGA WIN.
+ (BOOL)celebrateJackpotInView:(UIView *)hostView payout:(NSInteger)payout totalBet:(NSInteger)totalBet {
    if (!hostView || payout <= 0) return NO;
    return [self brs_celebrateInView:hostView payout:payout totalBet:totalBet jackpot:YES];
}

+ (BOOL)brs_celebrateInView:(UIView *)hostView payout:(NSInteger)payout totalBet:(NSInteger)totalBet jackpot:(BOOL)jackpot {
    NSInteger multiple = totalBet > 0 ? payout / totalBet : 0;
    BOOL mega = jackpot || multiple >= 40;
    // One celebration at a time: a new big win replaces the last
    // overlay instead of stacking another volcano/fireworks
    // emitter set on top of one that is still fading.
    [self dismissCelebrationsInView:hostView];

    UIView *overlay = [[UIView alloc] initWithFrame:hostView.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    overlay.userInteractionEnabled = NO;
    overlay.backgroundColor = UIColor.clearColor;
    overlay.tag = 90210;
    [hostView addSubview:overlay];
    CGSize size = overlay.bounds.size;
    BOOL reduceMotion = UIAccessibilityIsReduceMotionEnabled();

    if (!reduceMotion) {
        CAEmitterLayer *volcano = [self brs_coinVolcanoAt:CGPointMake(size.width / 2, size.height * 0.97)
                                                    width:MIN(150, size.width * 0.42) mega:mega];
        [overlay.layer addSublayer:volcano];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((mega ? 2.2 : 1.6) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            volcano.birthRate = 0;
        });
        NSArray<NSValue *> *spots = mega
            ? @[[NSValue valueWithCGPoint:CGPointMake(0.16, 0.20)], [NSValue valueWithCGPoint:CGPointMake(0.38, 0.12)],
                [NSValue valueWithCGPoint:CGPointMake(0.62, 0.22)], [NSValue valueWithCGPoint:CGPointMake(0.84, 0.13)],
                [NSValue valueWithCGPoint:CGPointMake(0.50, 0.30)]]
            : @[[NSValue valueWithCGPoint:CGPointMake(0.22, 0.18)], [NSValue valueWithCGPoint:CGPointMake(0.52, 0.11)],
                [NSValue valueWithCGPoint:CGPointMake(0.80, 0.19)]];
        [spots enumerateObjectsUsingBlock:^(NSValue *value, NSUInteger idx, BOOL *stop) {
            CGPoint fraction = value.CGPointValue;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(idx * 0.28 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (!overlay.superview) return;
                CAEmitterLayer *burst = [self brs_fireworkAt:CGPointMake(size.width * fraction.x, size.height * fraction.y)];
                [overlay.layer addSublayer:burst];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    burst.birthRate = 0;
                });
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [burst removeFromSuperlayer];
                });
            });
        }];
    }

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 0, size.width - 32, mega ? 74 : 60)];
    title.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    title.numberOfLines = 1;
    title.text = jackpot ? NSLocalizedStringWithDefaultValue(@"BRSlot.Win.Jackpot", nil, NSBundle.mainBundle, @"JACKPOT!", nil)
                 : multiple >= 40 ? NSLocalizedStringWithDefaultValue(@"BRSlot.Win.MegaWin", nil, NSBundle.mainBundle, @"MEGA WIN!", nil)
                 : multiple >= 30 ? NSLocalizedStringWithDefaultValue(@"BRSlot.Win.HugeWin", nil, NSBundle.mainBundle, @"HUGE WIN!", nil)
                                  : NSLocalizedString(@"BRSlot.Win.BigWin", nil);
    title.font = [UIFont systemFontOfSize:mega ? 58 : 46 weight:UIFontWeightBlack];
    title.textColor = [UIColor colorWithRed:1.00 green:0.80 blue:0.15 alpha:1];
    title.textAlignment = NSTextAlignmentCenter;
    title.adjustsFontSizeToFitWidth = YES;
    title.minimumScaleFactor = 0.6;
    title.layer.shadowColor = UIColor.blackColor.CGColor;
    title.layer.shadowOpacity = 0.5;
    title.layer.shadowRadius = 7;
    title.layer.shadowOffset = CGSizeMake(0, 3);
    // The amount is the number that matters, so it gets real size and
    // its own dark pill with a gold edge and a warm colored shadow.
    // At 21pt white with a faint shadow it washed out over the film
    // roll line, the stars, and the sunset art behind it.
    UILabel *sub = [UILabel new];
    // Full size, second line when it needs one: the amount never
    // shrinks or truncates to fit the pill.
    sub.numberOfLines = 0;
    sub.lineBreakMode = NSLineBreakByWordWrapping;
    sub.text = [NSString stringWithFormat:NSLocalizedString(@"BRSlot.Win.BigWinSub", nil), (long)payout, (long)multiple];
    sub.font = [UIFont monospacedDigitSystemFontOfSize:mega ? 32 : 28 weight:UIFontWeightBlack];
    sub.textColor = UIColor.whiteColor;
    sub.textAlignment = NSTextAlignmentCenter;
    sub.adjustsFontSizeToFitWidth = NO;
    sub.layer.shadowColor = UIColor.blackColor.CGColor;
    sub.layer.shadowOpacity = 0.9;
    sub.layer.shadowRadius = 3;
    sub.layer.shadowOffset = CGSizeMake(0, 2);
    // Measured only to size the banner's initial height; the pill
    // itself is constraint-driven below, so rotation re-wraps the
    // amount inside whatever width the banner actually has.
    CGFloat subTextWidth = [sub.text sizeWithAttributes:@{NSFontAttributeName: sub.font}].width;
    CGFloat pillWidth = MIN(size.width - 24, subTextWidth + 44);
    CGRect subRect = [sub.text boundingRectWithSize:CGSizeMake(MAX(44, pillWidth - 28), CGFLOAT_MAX)
                                            options:NSStringDrawingUsesLineFragmentOrigin
                                         attributes:@{NSFontAttributeName: sub.font}
                                            context:nil];
    CGFloat pillHeight = MAX(mega ? 48 : 44, ceil(subRect.size.height) + 16);
    UIView *amountPill = [UIView new];
    amountPill.translatesAutoresizingMaskIntoConstraints = NO;
    amountPill.backgroundColor = [UIColor colorWithRed:0.10 green:0.02 blue:0.20 alpha:0.82];
    amountPill.layer.cornerRadius = (mega ? 48 : 44) / 2;
    amountPill.layer.borderWidth = 1.5;
    amountPill.layer.borderColor = [UIColor colorWithRed:1.00 green:0.78 blue:0.18 alpha:0.90].CGColor;
    amountPill.layer.shadowColor = [UIColor colorWithRed:1.00 green:0.55 blue:0.05 alpha:1].CGColor;
    amountPill.layer.shadowOpacity = 0.65;
    amountPill.layer.shadowRadius = 12;
    amountPill.layer.shadowOffset = CGSizeMake(0, 3);
    sub.translatesAutoresizingMaskIntoConstraints = NO;
    [sub setContentHuggingPriority:UILayoutPriorityRequired
                           forAxis:UILayoutConstraintAxisHorizontal];
    [sub setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                         forAxis:UILayoutConstraintAxisHorizontal];
    [amountPill addSubview:sub];
    [NSLayoutConstraint activateConstraints:@[
        [sub.leadingAnchor constraintEqualToAnchor:amountPill.leadingAnchor constant:14],
        [sub.trailingAnchor constraintEqualToAnchor:amountPill.trailingAnchor constant:-14],
        [sub.topAnchor constraintEqualToAnchor:amountPill.topAnchor constant:8],
        [sub.bottomAnchor constraintEqualToAnchor:amountPill.bottomAnchor constant:-8],
        [amountPill.heightAnchor constraintGreaterThanOrEqualToConstant:mega ? 48 : 44],
    ]];
    // High on the screen, clear of the reels and controls: the
    // banner used to sit over the board for the whole celebration,
    // hiding the reveal it was celebrating. The overlay already
    // passes touches through; this keeps it out of the way visually.
    UIView *banner = [[UIView alloc] initWithFrame:CGRectMake(0, size.height * 0.14, size.width,
        CGRectGetMaxY(title.frame) + 4 + pillHeight)];
    // Full-width in either orientation, even if rotated mid-celebration.
    banner.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    banner.userInteractionEnabled = NO;
    [banner addSubview:title];
    [banner addSubview:amountPill];
    [NSLayoutConstraint activateConstraints:@[
        [amountPill.centerXAnchor constraintEqualToAnchor:banner.centerXAnchor],
        [amountPill.topAnchor constraintEqualToAnchor:banner.topAnchor
                                             constant:CGRectGetMaxY(title.frame) + 4],
        [amountPill.leadingAnchor constraintGreaterThanOrEqualToAnchor:banner.leadingAnchor constant:12],
        [amountPill.trailingAnchor constraintLessThanOrEqualToAnchor:banner.trailingAnchor constant:-12],
    ]];
    banner.transform = CGAffineTransformMakeScale(0.3, 0.3);
    banner.alpha = 0;
    [overlay addSubview:banner];
    [UIView animateWithDuration:0.55 delay:0 usingSpringWithDamping:0.55 initialSpringVelocity:0.8 options:0 animations:^{
        banner.transform = CGAffineTransformIdentity;
        banner.alpha = 1;
    } completion:nil];

    NSTimeInterval total = reduceMotion ? 1.8 : (mega ? 5.2 : 4.2);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(total * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [UIView animateWithDuration:0.35 animations:^{ overlay.alpha = 0; } completion:^(BOOL finished) {
            [overlay removeFromSuperview];
        }];
    });
    return YES;
}

+ (void)dismissCelebrationsInView:(UIView *)hostView {
    for (UIView *subview in [hostView.subviews copy]) {
        if (subview.tag != 90210) continue;
        [subview.layer removeAllAnimations];
        [subview removeFromSuperview];
    }
}

@end
