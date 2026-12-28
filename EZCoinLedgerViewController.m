// EZCoinLedgerViewController.m
// EZCompleteUI v1.4
//
// Purpose:
//   Admin-only ledger displaying every coin transaction across all users.
//   Connects to the get-admin-ledger edge function (mode=user), which requires
//   both a valid user JWT and an admin secret header. The secret is entered once
//   via an in-app prompt and stored in NSUserDefaults — it is never hardcoded in
//   the binary. A 403 response clears the stored secret and re-shows the prompt.
//
//   The summary header shows platform-wide totals (calls, coins spent, API cost,
//   margin, and coins currently in circulation). Individual rows show per-call
//   detail: email, feature, model, prompt snippet, coins charged, running balance,
//   token counts, API cost, and efficiency.
//
//   A search bar at the top filters by email (type "@") or feature name (anything
//   else — e.g. "tts", "chat", "image"). Feature filters accept a comma-separated
//   list: "chat, image" shows either, and with Exclude on, "slot, daily_reward"
//   hides both. Filters are sent to the server so paging
//   and aggregates always reflect the filtered set, not just the loaded page.
//
//   The Export button fetches all pages of the current filter (up to 2,000 rows)
//   and produces either a CSV file (for Numbers/Excel) or a formatted PDF report,
//   delivered via the standard iOS share sheet.
//
// DEBUG-only: excluded from Release builds entirely. The admin secret prompt is
//   real protection on its own, but per-call prompts, costs, and user data have
//   no business being reachable from a shipped binary. The call site in
//   EZCoinStoreViewController is gated to match; any non-DEBUG reference to this
//   class will fail to compile rather than silently shipping.
//
// v2.0 — Rename display name (admin)
//   - The per-account action sheet gains "Rename Display Name": enter a
//     new lounge display name for the account and it is set server-side
//     via admin-set-display-name (same JWT + admin-secret auth as the
//     ledger reads). The success alert shows the previous and new names
//     from the server's response.
//
// v1.9 — Comma-separated multi-filter
//   - The search field now splits on commas: each term is its own filter
//     value. Include mode matches a row when any term matches its
//     feature; Exclude mode drops a row when any term matches. A term
//     containing "@" is an account email: normally it narrows the list
//     to that account, combined with any feature terms; with Exclude on,
//     email terms hide those accounts instead (several allowed).
//   - get-admin-ledger accepts the comma list in feature= and
//     exclude_feature= (single values behave as before), so paging,
//     aggregates, and exports all reflect the multi-filter.
//
// v1.8 — Status display, copyable cards, status filter
//   - Cards now show an explicit status label (Completed / Pending / Error)
//     next to the existing status dot, and an error message line (from
//     error_text, per get-admin-ledger's ez_all_ledger_rows select) when
//     status = "error".
//   - Long-press on any card copies a plain-text summary of that transaction
//     to the pasteboard (haptic + brief flash for feedback).
//   - Search bar gained a scope bar (All / Completed / Pending / Error).
//     get-admin-ledger has no status query param, so this filters
//     client-side over whatever rows are already loaded rather than
//     refetching; scrolling near the bottom still pages in more rows from
//     the server as before, which then also get filtered.
//
// v1.7 — CSV data quality fixes
//   - Double header row: the appendString call was split across three string
//     literals during a prior fix pass, producing the first 10 column names
//     twice. Consolidated back into a single string.
//   - Floating-point margin % and cost/100 columns (e.g. 78.15000000000001):
//     new csvRound:decimals: helper formats numeric fields to a fixed decimal
//     count before writing to CSV, preventing JS float artifacts from the
//     server appearing in the exported file.
//   - TTS model column showed raw voice IDs (e.g. nPczCjzI2devNBz1zQrb)
//     instead of a human-readable name. New csvEscapeModel:feature: helper
//     detects TTS voice IDs (16+ char alphanumeric, no hyphens, feature=tts)
//     and replaces them with "TTS Voice" in the export.
//
// v1.6 — CSV export crash fix
//   - csvEscape: parameter changed from NSString * to id. JSON null fields
//     deserialise to [NSNull null], which is truthy and passes through ?: @""
//     unchanged. Calling containsString: on NSNull crashes with "unrecognized
//     selector" (EXC_CRASH / SIGABRT). Method now guards NSNull and non-string
//     types explicitly and converts them to strings via -description.
//   - Fixed @"\\n" → @"\n" in the same method (newlines in CSV values were
//     not being detected and quoted correctly).
//   - generateCSVFromRows: numeric fields replaced ?: @"0" / ?: @"" with a
//     jsonNum block helper that guards both nil and NSNull, so null numeric
//     fields produce "0" or "" rather than "<null>" in the exported file.
//
// v1.5 — Credit row display
//   - EZAdminLedgerCell now handles direction = "credit" rows returned by the
//     updated ez_all_ledger_rows view: coins show as "+5 coins" in green
//     rather than "−5 coins" in orange; token/image/cost fields are suppressed
//     since they are NULL for credit rows and would otherwise show as zeroes.
//   - friendlyFeature: added daily_reward, topup, subscription_renewal,
//     adjustment so credit rows show readable names instead of raw keys.
//
// v1.4 — Export feature
//   - Export button (nav bar, left of Refresh) fetches the full filtered dataset
//     and presents a CSV or PDF via UIActivityViewController
//   - activeFilterQueryString: helper centralises filter param construction so
//     fetchPage: and the export fetch always use identical params
//   - Large-dataset warning (>2,000 rows) with option to cancel before exporting
//   - CSV: RFC-4180 compliant, all key columns, opens in Numbers/Excel
//   - PDF: HTML-rendered via UIMarkupTextPrintFormatter, landscape US Letter,
//     repeating header row across pages, colour-coded debit/credit/error rows
//
// v1.3 — Coins in circulation + search/filter
//   - Search/filter bar: "@" → email filter, else → feature name filter
//     (e.g. "tts", "chat", "image"). Debounced 0.4s, fires immediately on
//     Search key. Summary subtitle and empty-state label reflect active filter.
//   - Summary header now shows platform-wide coins in circulation plus a drift
//     warning if the coin_transactions ledger total disagrees with the sum of
//     live subscriptions.coins_balance values
//
// v1.2 — All-users admin view
//   - Endpoint changed from get-usage-log to get-admin-ledger (mode=user)
//   - Admin secret prompt added; secret stored in NSUserDefaults, never binary
//   - Added user_email and ip_address per row
//   - Summary header shows all-users aggregate instead of personal balance
//   - implied_margin_pct now read from server; client-side calc removed
//
// v1.1 — Initial admin port
//   - Whole file wrapped in #if DEBUG

#import "EZCoinLedgerViewController.h"
#import "helpers.h"
#import "EZTheme.h"
#import "EZAuthManager.h"

#if DEBUG

static NSString *const kAdminLedgerBase    = @"https://spuoimtqofhbdzosrbng.supabase.co";
static NSString *const kAdminLedgerPath    = @"/functions/v1/get-admin-ledger";
// NOTE: placeholder path — point this at whatever edge function actually
// performs manual coin grants server-side (must log a manual_grant row to
// coin_transactions and bump the user's balance). Adjust the payload keys
// in performGrantCoinsForUserId:email:amount:reason: to match it.
static NSString *const kGrantCoinsPath     = @"/functions/v1/grant-admin-coins";
static NSString *const kRenameDisplayNamePath = @"/functions/v1/admin-set-display-name";
static NSString *const kAdminSecretUDKey   = @"EZAdminSecret";   // NSUserDefaults key
static NSString *const kLedgerCellID       = @"EZAdminLedgerCell";

// Export-only masking. The in-app ledger always shows full values; only the
// CSV/PDF files that leave the device are masked, so an export can be shared
// (e.g. with an LLM) without handing over every user's email and IP address.
// Email keeps the first half of the name part (enough for the admin to look
// the account up by prefix) with the domain whole; an IPv4 address keeps its
// first and last octets with the middle masked.
static NSString *EZLedgerMaskEmail(id rawValue) {
    if (!rawValue || [rawValue isKindOfClass:[NSNull class]]) return @"";
    NSString *email = [rawValue isKindOfClass:[NSString class]] ? (NSString *)rawValue : [rawValue description];
    NSRange at = [email rangeOfString:@"@"];
    if (at.location == NSNotFound) {
        NSUInteger keep = (email.length + 1) / 2;
        return [[email substringToIndex:keep] stringByAppendingString:@"•••"];
    }
    NSString *local  = [email substringToIndex:at.location];
    NSString *domain = [email substringFromIndex:at.location];
    NSUInteger keep = (local.length + 1) / 2;
    return [NSString stringWithFormat:@"%@•••%@", [local substringToIndex:keep], domain];
}

static NSString *EZLedgerMaskIP(id rawValue) {
    if (!rawValue || [rawValue isKindOfClass:[NSNull class]]) return @"";
    NSString *ip = [rawValue isKindOfClass:[NSString class]] ? (NSString *)rawValue : [rawValue description];
    if ([ip containsString:@"."]) {
        NSArray<NSString *> *parts = [ip componentsSeparatedByString:@"."];
        if (parts.count == 4) return [NSString stringWithFormat:@"%@.•••.•••.%@", parts[0], parts[3]];
    }
    if ([ip containsString:@":"]) {
        NSArray<NSString *> *parts = [ip componentsSeparatedByString:@":"];
        if (parts.count >= 3) return [NSString stringWithFormat:@"%@:•••:%@", parts.firstObject, parts.lastObject];
    }
    return ip;
}

// Cost breakeven thresholds ($ per 100 coins) — matches edge function constants
static double const kBreakevenBest  = 0.80;  // Ultra tier
static double const kBreakevenWorst = 1.25;  // Basic tier

// ── Colors ────────────────────────────────────────────────────────────────────

static UIColor *EZGold(void)  { return [EZTheme goldColor]; }
static UIColor *EZBg(void)    { return [EZTheme backgroundColor]; }
static UIColor *EZCard(void)  { return [EZTheme cardColor]; }
static UIColor *EZMuted(void) { return [[EZTheme secondaryTextColor] colorWithAlphaComponent:0.75]; }
// Lighter than EZMuted — for the date/time and IP fields, which were
// previously near-illegible against the dark card background.
static UIColor *EZMutedLight(void) { return [EZTheme secondaryTextColor]; }

// Link styling for email addresses: system blue, underlined, semibold —
// reads as tappable at a glance. Applied to the row email (tap copies,
// double-tap mails) and to recent-purchase emails in the summary header.
static NSDictionary<NSAttributedStringKey, id> *EZLedgerEmailLinkAttributes(CGFloat fontSize) {
    UIColor *linkBlue = [UIColor systemBlueColor];
    return @{
        NSFontAttributeName: [UIFont systemFontOfSize:fontSize weight:UIFontWeightSemibold],
        NSForegroundColorAttributeName: linkBlue,
        NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle),
        NSUnderlineColorAttributeName: [linkBlue colorWithAlphaComponent:0.55],
    };
}

// Styled confirmation toast pinned above the safe-area bottom of the
// window, so it stays put while the table scrolls underneath it.
// Shared by ledger-row copy actions and recent-purchase email taps.
static void EZLedgerShowCopiedToast(NSString *message, UIWindow *window) {
    if (!window) return;
    const NSInteger toastTag = 0xE21ED6;
    [[window viewWithTag:toastTag] removeFromSuperview];

    UIView *toast = [[UIView alloc] init];
    toast.tag = toastTag;
    toast.translatesAutoresizingMaskIntoConstraints = NO;
    toast.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.92];
    toast.layer.cornerRadius = 18;
    toast.layer.borderWidth = 1;
    toast.layer.borderColor = [[EZTheme goldColor] colorWithAlphaComponent:0.65].CGColor;
    toast.layer.shadowColor = [UIColor blackColor].CGColor;
    toast.layer.shadowOpacity = 0.35;
    toast.layer.shadowRadius = 12;
    toast.layer.shadowOffset = CGSizeMake(0, 4);
    toast.alpha = 0;
    toast.userInteractionEnabled = NO;

    UILabel *label = [[UILabel alloc] init];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    label.textColor = [UIColor whiteColor];
    label.numberOfLines = 0;
    label.textAlignment = NSTextAlignmentCenter;
    label.text = [NSString stringWithFormat:@"✓ %@", message];
    [toast addSubview:label];
    [window addSubview:toast];

    [NSLayoutConstraint activateConstraints:@[
        [label.topAnchor constraintEqualToAnchor:toast.topAnchor constant:11],
        [label.bottomAnchor constraintEqualToAnchor:toast.bottomAnchor constant:-11],
        [label.leadingAnchor constraintEqualToAnchor:toast.leadingAnchor constant:18],
        [label.trailingAnchor constraintEqualToAnchor:toast.trailingAnchor constant:-18],
        [toast.centerXAnchor constraintEqualToAnchor:window.centerXAnchor],
        [toast.bottomAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.bottomAnchor constant:-24],
        [toast.leadingAnchor constraintGreaterThanOrEqualToAnchor:window.leadingAnchor constant:24],
        [toast.trailingAnchor constraintLessThanOrEqualToAnchor:window.trailingAnchor constant:-24],
    ]];
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, message);

    [UIView animateWithDuration:0.22 animations:^{ toast.alpha = 1; } completion:^(BOOL finished) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [UIView animateWithDuration:0.28 animations:^{ toast.alpha = 0; } completion:^(BOOL done) {
                [toast removeFromSuperview];
            }];
        });
    }];
}

// ── Efficiency color ──────────────────────────────────────────────────────────

static UIColor *efficiencyColor(double costPer100) {
    if (costPer100 <= kBreakevenBest)  return [UIColor systemGreenColor];
    if (costPer100 <= kBreakevenWorst) return [UIColor systemOrangeColor];
    return [UIColor systemRedColor];
}

// ── Date formatter ────────────────────────────────────────────────────────────

static NSDateFormatter *sharedDisplayFormatter(void) {
    static NSDateFormatter *formatter;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [NSDateFormatter new];
        formatter.locale     = [NSLocale currentLocale];
        // Ledger timestamps are stored by Supabase in UTC. Always show
        // them in the user's local time zone.
        formatter.timeZone   = [NSTimeZone localTimeZone];
        formatter.dateFormat = @"MMM d, h:mm a z";
    });
    return formatter;
}

// Supabase emits UTC timestamps such as "2026-09-19T22:32:00.000Z". Parsing
// only the first 19 characters without a time zone makes 22:32 look like local
// time; preserve the UTC meaning first, then let sharedDisplayFormatter convert
// it to local time for the card.
static NSDate *dateFromLedgerISOString(NSString *isoDate) {
    if (isoDate.length == 0) return nil;

    static NSDateFormatter *withMilliseconds;
    static NSDateFormatter *withoutMilliseconds;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSLocale *posixLocale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        withMilliseconds = [NSDateFormatter new];
        withMilliseconds.locale = posixLocale;
        withMilliseconds.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSSZZZZZ";
        withoutMilliseconds = [NSDateFormatter new];
        withoutMilliseconds.locale = posixLocale;
        withoutMilliseconds.dateFormat = @"yyyy-MM-dd'T'HH:mm:ssZZZZZ";
    });

    NSDate *date = [withMilliseconds dateFromString:isoDate]
        ?: [withoutMilliseconds dateFromString:isoDate];
    if (date || isoDate.length < 19) return date;

    // Defensive fallback for legacy rows with no explicit offset. Their
    // created_at values were still written in UTC by the backend.
    NSDateFormatter *legacyParser = [NSDateFormatter new];
    legacyParser.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    legacyParser.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    legacyParser.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss";
    return [legacyParser dateFromString:[isoDate substringToIndex:19]];
}

// Export timestamps in the user's local time zone, human format —
// never a raw ISO string.
static NSString *EZLedgerLocalDateString(id value) {
    NSString *iso = [value isKindOfClass:NSString.class] ? value : @"";
    NSDate *date = dateFromLedgerISOString(iso);
    if (!date) return @"";
    static NSDateFormatter *exportFormatter;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        exportFormatter = [NSDateFormatter new];
        exportFormatter.locale = [NSLocale currentLocale];
        exportFormatter.dateFormat = @"yyyy-MM-dd h:mm a";
    });
    exportFormatter.timeZone = [NSTimeZone localTimeZone];
    return [exportFormatter stringFromDate:date];
}

// ── Coin count formatter ──────────────────────────────────────────────────────
// Circulation totals run into 5+ digits quickly — grouping separators make
// them readable at a glance instead of a wall of digits.

static NSString *formattedCoinCount(NSInteger count) {
    static NSNumberFormatter *formatter;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [NSNumberFormatter new];
        formatter.numberStyle          = NSNumberFormatterDecimalStyle;
        formatter.usesGroupingSeparator = YES;
        formatter.groupingSeparator      = @",";
    });
    return [formatter stringFromNumber:@(count)] ?: [NSString stringWithFormat:@"%ld", (long)count];
}

// ── Admin ledger row cell ─────────────────────────────────────────────────────
// Shows all fields returned by get-admin-ledger mode=user, including user
// identity fields (email, IP) that are only available via the admin endpoint.

// Fired when the user double-taps the card's + button. userId/email describe
// the account the row belongs to, so the presenting VC can build a grant
// request without reaching back into the row dictionary itself.
typedef void (^EZGrantCoinsHandler)(NSString *userId, NSString *email);

@interface EZAdminLedgerCell : UITableViewCell
- (void)configureWithRow:(NSDictionary *)row;
+ (CGFloat)rowHeight;
+ (CGFloat)rowHeightForRow:(NSDictionary *)row;
@property (nonatomic, copy) EZGrantCoinsHandler grantCoinsHandler;
@end

@implementation EZAdminLedgerCell {
    UIView  *_card;
    UILabel *_featureLabel;
    UILabel *_modelLabel;
    UILabel *_userEmailLabel;   // user_email — admin-only field
    UILabel *_ipLabel;          // ip_address — admin-only field
    UILabel *_promptLabel;
    UILabel *_coinsLabel;
    UILabel *_balanceLabel;
    UILabel *_tokensLabel;
    UILabel *_imagesLabel;
    UILabel *_costLabel;
    UILabel *_effLabel;
    UILabel *_timeLabel;
    UIView  *_statusDot;
    UILabel *_statusLabel;      // "Completed" / "Pending" / "Error" text next to the dot
    UILabel *_errorLabel;       // error_message text, only populated when status = "error"
    UIView  *_grantButton;      // small "+" affordance, double-tap opens the grant-coins sheet
    UILabel *_grantButtonLabel;
    NSString *_contactEmail;
    NSString *_contactUserId;
    NSString *_contactFeature;
    NSString *_contactModel;
    NSString *_contactPrompt;
    NSString *_contactDateTime;
    NSString *_contactCoinChange;
    NSString *_contactBalanceAfter;
    NSString *_contactTokens;
    NSString *_contactCost;
    NSString *_contactStatus;
    NSString *_contactErrorMessage;
    BOOL _isPennySlotAudit;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style
              reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];
    self.selectionStyle  = UITableViewCellSelectionStyleNone;

    _card = [UIView new];
    _card.backgroundColor    = EZCard();
    _card.layer.cornerRadius = 12;
    _card.layer.borderWidth  = 0.5;
    _card.layer.borderColor  = [UIColor colorWithWhite:1 alpha:0.08].CGColor;
    [self.contentView addSubview:_card];

    // Helper block — creates a label, adds it to the card, returns it
    UILabel* (^makeLabel)(CGFloat, UIFontWeight, UIColor *, NSInteger) =
    ^UILabel *(CGFloat size, UIFontWeight weight, UIColor *color, NSInteger lines) {
        UILabel *label       = [UILabel new];
        label.adjustsFontSizeToFitWidth = YES;
        label.minimumScaleFactor = 0.5;
        label.font           = [UIFont systemFontOfSize:size weight:weight];
        label.textColor      = color;
        label.numberOfLines  = (int)lines;
        [self->_card addSubview:label];
        return label;
    };

    _featureLabel   = makeLabel(13, UIFontWeightBold,    EZGold(),                              1);
    _modelLabel     = makeLabel(11, UIFontWeightRegular, EZMuted(),                             1);
    _userEmailLabel = makeLabel(13, UIFontWeightMedium,  [UIColor systemBlueColor],              2);
    _userEmailLabel.userInteractionEnabled = YES;
    // The email gets its own full-width row (see layoutSubviews) at full
    // size: no shrink-to-fit, and a long address wraps mid-string onto the
    // second line instead of truncating or shrinking to unreadable.
    _userEmailLabel.adjustsFontSizeToFitWidth = NO;
    _userEmailLabel.lineBreakMode = NSLineBreakByCharWrapping;

    // Single tap copies just the email address; double tap opens the mailto
    // compose sheet (existing behavior). The single-tap recognizer must wait
    // for the double-tap one to fail before firing, or every double tap would
    // also fire a spurious single-tap copy first.
    UITapGestureRecognizer *emailSingleTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(copyEmailTapped:)];
    emailSingleTap.numberOfTapsRequired = 1;
    UITapGestureRecognizer *emailDoubleTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(contactUser:)];
    emailDoubleTap.numberOfTapsRequired = 2;
    [emailSingleTap requireGestureRecognizerToFail:emailDoubleTap];
    [_userEmailLabel addGestureRecognizer:emailSingleTap];
    [_userEmailLabel addGestureRecognizer:emailDoubleTap];

    _ipLabel        = makeLabel(12, UIFontWeightRegular, EZMutedLight(),                        1);
    // Slot audits intentionally use one row per reel. Allow enough room for
    // the complete outcome rather than truncating it into a two-line snippet.
    _promptLabel    = makeLabel(12, UIFontWeightRegular, [UIColor colorWithWhite:0.80 alpha:1], 12);
    _promptLabel.lineBreakMode = NSLineBreakByWordWrapping;
    _promptLabel.userInteractionEnabled = YES;
    // Tap the prompt to copy just its text, separate from the long-press
    // "copy everything" gesture on the card as a whole.
    [_promptLabel addGestureRecognizer:[[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(copyPromptTapped:)]];
    _coinsLabel     = makeLabel(14, UIFontWeightBold,    [UIColor systemOrangeColor],           1);
    _balanceLabel   = makeLabel(16, UIFontWeightSemibold, [UIColor whiteColor],                  1);
    _tokensLabel    = makeLabel(11, UIFontWeightRegular, [UIColor colorWithWhite:0.60 alpha:1], 1);
    _imagesLabel    = makeLabel(11, UIFontWeightRegular, [UIColor colorWithWhite:0.60 alpha:1], 1);
    // Keep the per-call API cost prominent: it is the bottom-left value in
    // each ledger card and needs to remain readable at a glance.
    _costLabel      = makeLabel(16, UIFontWeightSemibold, [UIColor whiteColor],                  1);
    _effLabel       = makeLabel(14, UIFontWeightSemibold,[UIColor systemGreenColor],            1);
    _timeLabel      = makeLabel(13, UIFontWeightMedium,  [UIColor colorWithWhite:0.88 alpha:1], 1);
    _timeLabel.textAlignment = NSTextAlignmentRight;

    _coinsLabel.textAlignment   = NSTextAlignmentRight;
    _balanceLabel.textAlignment = NSTextAlignmentRight;
    // No shrink-to-fit on the headline fields: a squeezed feature name,
    // timestamp, or balance is unreadable. Layout below gives each of
    // these its own unobstructed space at full size.
    _featureLabel.adjustsFontSizeToFitWidth = NO;
    _timeLabel.adjustsFontSizeToFitWidth    = NO;
    _coinsLabel.adjustsFontSizeToFitWidth   = NO;
    _balanceLabel.adjustsFontSizeToFitWidth = NO;

    _statusDot = [UIView new];
    _statusDot.layer.cornerRadius = 4;
    [_card addSubview:_statusDot];

    _statusLabel = makeLabel(10, UIFontWeightBold, EZMuted(), 1);

    _errorLabel = makeLabel(11, UIFontWeightMedium, [UIColor systemRedColor], 2);
    _errorLabel.hidden = YES;

    // Long-press anywhere on the card copies a plain-text summary of the
    // transaction to the pasteboard.
    _card.userInteractionEnabled = YES;
    [_card addGestureRecognizer:[[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(copyCardTapped:)]];

    // "+" affordance — vertically centered on the right edge of the card.
    // Double-tap (not single-tap) opens the grant-coins sheet, since this
    // moves real value onto an account and shouldn't fire on a stray touch.
    _grantButton = [UIView new];
    _grantButton.backgroundColor    = [[EZTheme goldColor] colorWithAlphaComponent:0.16];
    _grantButton.layer.borderWidth  = 1;
    _grantButton.layer.borderColor  = [EZGold() colorWithAlphaComponent:0.55].CGColor;
    _grantButton.userInteractionEnabled = YES;
    [_card addSubview:_grantButton];

    _grantButtonLabel = [UILabel new];
    _grantButtonLabel.adjustsFontSizeToFitWidth = YES;
    _grantButtonLabel.minimumScaleFactor = 0.5;
    _grantButtonLabel.text = @"+";
    _grantButtonLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
    _grantButtonLabel.textColor = EZGold();
    _grantButtonLabel.textAlignment = NSTextAlignmentCenter;
    _grantButtonLabel.userInteractionEnabled = NO;
    [_grantButton addSubview:_grantButtonLabel];

    UITapGestureRecognizer *grantDoubleTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(grantButtonTapped:)];
    grantDoubleTap.numberOfTapsRequired = 2;
    [_grantButton addGestureRecognizer:grantDoubleTap];

    return self;
}

- (void)configureWithRow:(NSDictionary *)row {
    // Safe value extractor — handles NSNull and non-string types from JSON
    NSString *(^safeString)(id) = ^NSString *(id value) {
        if (!value || value == (id)[NSNull null]) return @"";
        if ([value isKindOfClass:[NSString class]]) return (NSString *)value;
        if ([value respondsToSelector:@selector(stringValue)]) return [value stringValue];
        return @"";
    };

    // Feature + model
    NSString *featureKey = safeString(row[@"feature"]);
    _isPennySlotAudit = [featureKey isEqualToString:@"brainrot_penny_slots"];
    _featureLabel.text   = [self friendlyFeature:featureKey.length ? featureKey : @"unknown"];
    _modelLabel.text     = safeString(row[@"model"]);
    _contactModel        = _modelLabel.text;

    // Fast Mode (ez-chat v1.12+): chat rows carry the mode the request
    // actually ran in. Show it next to the model so a charge can be
    // checked against its multiplier at a glance. The field is absent
    // on older rows — the label then stays exactly as it was.
    NSString *fastMode = safeString(row[@"fast_mode"]);
    if (fastMode.length) {
        NSString *modeLabel = (@{ @"standard":  @"Standard",
                                  @"flex":      @"Flex",
                                  @"fast":      @"Fast",
                                  @"ultrafast": @"Ultrafast" })[fastMode];
        if (modeLabel) {
            _modelLabel.text = [NSString stringWithFormat:@"%@ \u00b7 %@", _modelLabel.text, modeLabel];
        }
    }

    // User identity (admin-only fields)
    NSString *email = safeString(row[@"user_email"]);
    NSString *ip    = safeString(row[@"ip_address"]);
    _contactEmail = email;
    _contactUserId = safeString(row[@"user_id"]);
    _contactFeature = _featureLabel.text;
    BOOL hasContactEmail = [email containsString:@"@"] && ![email containsString:@" "];
    if (hasContactEmail) {
        _userEmailLabel.attributedText = [[NSAttributedString alloc]
            initWithString:email attributes:EZLedgerEmailLinkAttributes(13)];
        _userEmailLabel.accessibilityTraits |= UIAccessibilityTraitLink;
    } else {
        _userEmailLabel.attributedText = nil;
        _userEmailLabel.text = email.length ? email : NSLocalizedString(@"EZLedger.UnknownUser", nil);
        _userEmailLabel.accessibilityTraits &= ~UIAccessibilityTraitLink;
    }
    _userEmailLabel.alpha = hasContactEmail ? 1.0 : 0.55;
    _ipLabel.text        = ip.length   ? [NSString stringWithFormat:@"IP: %@", ip] : @"";

    // Prompt
    NSString *prompt  = safeString(row[@"prompt"]);
    _promptLabel.text = prompt.length ? prompt : NSLocalizedString(@"EZLedger.NoPromptRecorded", nil);
    _promptLabel.textColor = prompt.length
        ? [UIColor colorWithWhite:0.78 alpha:1] : EZMuted();
    _contactPrompt = prompt;

    // Coins + running balance
    // direction = "credit" for daily claims, top-ups, subscription renewals,
    // and adjustments; "debit" for feature usage. Credits show green with a +,
    // debits show orange with a −. Missing direction defaults to debit so
    // existing rows display correctly before the new view is deployed.
    NSString  *direction     = safeString(row[@"direction"]);
    BOOL       isCredit      = [direction isEqualToString:@"credit"];
    NSInteger  coinsCharged  = [row[@"coins_charged"]   integerValue];
    NSInteger  runningBalance = [row[@"running_balance"] integerValue];
    NSInteger  quantity      = [row[@"quantity"]         integerValue];

    if (isCredit) {
        _coinsLabel.text      = [NSString stringWithFormat:NSLocalizedString(@"EZLedger.LdCoins", nil), formattedCoinCount(coinsCharged)];
        _coinsLabel.textColor = [UIColor systemGreenColor];
    } else {
        _coinsLabel.text = quantity > 1
            ? [NSString stringWithFormat:@"−%@ coins ×%@", formattedCoinCount(coinsCharged), formattedCoinCount(quantity)]
            : [NSString stringWithFormat:@"−%@ coins", formattedCoinCount(coinsCharged)];
        _coinsLabel.textColor = [UIColor systemOrangeColor];
    }
    _balanceLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZLedger.BalanceAfterLd", nil), formattedCoinCount(runningBalance)];
    _contactCoinChange = _coinsLabel.text;
    _contactBalanceAfter = [NSString stringWithFormat:@"%@ coins", formattedCoinCount(runningBalance)];

    // Token counts, image counts, API cost, and efficiency are meaningless for
    // credit rows (no model was called). Suppress them so the card doesn't
    // show "In: 0 / Out: 0 tokens" and "API cost: $0.0000" for a daily claim.
    if (isCredit) {
        _tokensLabel.text  = @"";
        _imagesLabel.text  = @"";
        _costLabel.text    = @"";
        _effLabel.text     = @"";
        _contactTokens     = @"";
        _contactCost       = @"";
    } else {
        // Token counts
        id inputTokens  = row[@"input_tokens"];
        id outputTokens = row[@"output_tokens"];
        if (inputTokens && ![inputTokens isKindOfClass:[NSNull class]]) {
            _tokensLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZLedger.InOutTokens", nil),
                                 inputTokens, outputTokens ?: @"0"];
        } else {
            _tokensLabel.text = @"";
        }
        _contactTokens = _tokensLabel.text;

        // Image counts
        id imagesReturned  = row[@"images_returned"];
        id imagesRequested = row[@"images_requested"];
        if (imagesReturned && ![imagesReturned isKindOfClass:[NSNull class]]) {
            _imagesLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZLedger.ImagesReturnedRequested", nil),
                                 imagesReturned, imagesRequested ?: @"?"];
        } else {
            _imagesLabel.text = @"";
        }

        // API cost
        id apiCostValue = row[@"api_cost_usd"];
        if (apiCostValue && ![apiCostValue isKindOfClass:[NSNull class]]) {
            _costLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZLedger.ApiCost4f", nil), [apiCostValue doubleValue]];
        } else {
            _costLabel.text = @"";
        }
        _contactCost = _costLabel.text;

        // Cost per 100 coins efficiency
        id effValue = row[@"cost_per_100_coins"];
        if (effValue && ![effValue isKindOfClass:[NSNull class]]) {
            double eff          = [effValue doubleValue];
            _effLabel.text      = [NSString stringWithFormat:NSLocalizedString(@"EZLedger.4f100Coins", nil), eff];
            _effLabel.textColor = efficiencyColor(eff);
        } else {
            _effLabel.text      = @"—";
            _effLabel.textColor = EZMuted();
        }
    }

    // Timestamp
    NSString *isoDate = safeString(row[@"created_at"]);
    NSDate *parsedDate = dateFromLedgerISOString(isoDate);
    _timeLabel.text = parsedDate ? [sharedDisplayFormatter() stringFromDate:parsedDate] : @"";
    _contactDateTime = _timeLabel.text.length ? _timeLabel.text : @"Not recorded";

    // Status dot + label
    NSString *status = safeString(row[@"status"]);
    if (!status.length) status = @"complete";
    _contactStatus = status.capitalizedString;
    if ([status isEqualToString:@"pending"]) {
        _statusDot.backgroundColor  = [UIColor systemYellowColor];
        _statusLabel.text           = NSLocalizedString(@"EZLedger.Pending", nil);
        _statusLabel.textColor      = [UIColor systemYellowColor];
    } else if ([status isEqualToString:@"error"]) {
        _statusDot.backgroundColor  = [UIColor systemRedColor];
        _statusLabel.text           = NSLocalizedString(@"EZLedger.Error", nil);
        _statusLabel.textColor      = [UIColor systemRedColor];
    } else {
        _statusDot.backgroundColor  = [UIColor systemGreenColor];
        _statusLabel.text           = NSLocalizedString(@"EZLedger.Completed", nil);
        _statusLabel.textColor      = [UIColor systemGreenColor];
    }

    // Error message — the get-admin-ledger edge function returns this as
    // error_text (confirmed from index.ts's ez_all_ledger_rows select list).
    if ([status isEqualToString:@"error"]) {
        NSString *errorMessage = safeString(row[@"error_text"]);
        _contactErrorMessage = errorMessage.length ? errorMessage : NSLocalizedString(@"EZLedger.NoErrorMessageRecorded", nil);
        _errorLabel.text = [NSString stringWithFormat:@"⚠️ %@", _contactErrorMessage];
        _errorLabel.hidden = NO;
    } else {
        _contactErrorMessage = @"";
        _errorLabel.text = @"";
        _errorLabel.hidden = YES;
    }

    [self setNeedsLayout];
}

// Long-press anywhere on the card copies a plain-text summary of the
// transaction to the pasteboard. Gives a quick flash + haptic as feedback
// since there's no toast/snackbar system in this view.
- (void)copyCardTapped:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;

    NSMutableString *summary = [NSMutableString new];
    [summary appendFormat:@"%@\n", _contactFeature.length ? _contactFeature : @"Transaction"];
    if (_contactModel.length)        [summary appendFormat:@"Model: %@\n", _contactModel];
    if (_contactEmail.length)        [summary appendFormat:@"User: %@\n", _contactEmail];
    [summary appendFormat:@"Status: %@\n", _contactStatus.length ? _contactStatus : @"Unknown"];
    if (_contactErrorMessage.length) [summary appendFormat:NSLocalizedString(@"EZLedger.ErrorN", nil), _contactErrorMessage];
    [summary appendFormat:@"Date: %@\n", _contactDateTime.length ? _contactDateTime : @"Not recorded"];
    if (_contactCoinChange.length)   [summary appendFormat:@"Coins: %@\n", _contactCoinChange];
    if (_contactBalanceAfter.length) [summary appendFormat:@"Balance after: %@\n", _contactBalanceAfter];
    if (_contactTokens.length)       [summary appendFormat:@"%@\n", _contactTokens];
    if (_contactCost.length)         [summary appendFormat:@"%@\n", _contactCost];
    if (_contactPrompt.length)       [summary appendFormat:NSLocalizedString(@"EZLedger.PromptN", nil), _contactPrompt];

    [UIPasteboard generalPasteboard].string = summary;

    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleMedium];
    [haptic impactOccurred];

    UIColor *originalColor = _card.backgroundColor;
    [UIView animateWithDuration:0.12 animations:^{
        self->_card.backgroundColor = [[EZTheme goldColor] colorWithAlphaComponent:0.25];
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.25 animations:^{
            self->_card.backgroundColor = originalColor;
        }];
    }];
}

// Brief highlight flash on an arbitrary view — shared feedback for the
// smaller, single-field copy actions (email alone, prompt alone), distinct
// from the full-card flash used by the long-press "copy everything" gesture.
- (void)flashFeedbackView:(UIView *)view {
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];

    UIColor *originalColor = view.backgroundColor;
    [UIView animateWithDuration:0.10 animations:^{
        view.backgroundColor = [[EZTheme goldColor] colorWithAlphaComponent:0.30];
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.22 animations:^{
            view.backgroundColor = originalColor;
        }];
    }];
}

// Single tap on the email label — copies just the email address, as opposed
// to the double-tap gesture on the same label which opens the mail compose
// sheet, and the long-press-anywhere gesture which copies the whole card.
- (void)copyEmailTapped:(UITapGestureRecognizer *)gesture {
    if (_contactEmail.length == 0) return;
    [UIPasteboard generalPasteboard].string = _contactEmail;
    [self flashFeedbackView:_userEmailLabel];
    [self showCopiedToast:NSLocalizedString(@"EZLedger.EmailCopied", nil)];
}

// Styled confirmation toast — shared implementation above.
- (void)showCopiedToast:(NSString *)message {
    EZLedgerShowCopiedToast(message, self.window);
}

// Single tap on the prompt label — copies just the prompt text.
- (void)copyPromptTapped:(UITapGestureRecognizer *)gesture {
    if (_contactPrompt.length == 0) return;
    [UIPasteboard generalPasteboard].string = _contactPrompt;
    [self flashFeedbackView:_promptLabel];
}

// Double tap on the "+" — hands off to the presenting view controller via
// grantCoinsHandler, since the cell has no access to the admin secret / JWT
// needed to actually perform the grant.
- (void)grantButtonTapped:(UITapGestureRecognizer *)gesture {
    if (!self.grantCoinsHandler) return;
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleMedium];
    [haptic impactOccurred];
    self.grantCoinsHandler(_contactUserId, _contactEmail);
}

// Tapping an email address opens the user's chosen mail app with a concise,
// contextual follow-up ready to send. Prompt contents stay out of the draft
// because ledger prompts can contain sensitive user-provided information.
- (void)contactUser:(UITapGestureRecognizer *)gesture {
    if (_contactEmail.length == 0 || ![_contactEmail containsString:@"@"]) return;

    NSString *feature = _contactFeature.length ? _contactFeature : @"recent";
    NSString *subject = [NSString stringWithFormat:@"EZCompleteAI — about your %@ request", feature];
    NSString *body = [NSString stringWithFormat:
                      @"Hi,\n\nI'm following up about your %@ request in EZCompleteAI.\n\n"
                      @"Transaction details:\n"
                      @"• Date and time: %@\n"
                      @"• Status: %@\n"
                      @"• Coins charged/credited: %@\n"
                      @"• Balance after this transaction: %@\n\n"
                      @"The balance shown is the ledger balance after this transaction's credits and deductions were applied.\n\n"
                      @"Best,",
                      feature,
                      _contactDateTime.length ? _contactDateTime : @"Not recorded",
                      _contactStatus.length ? _contactStatus : @"Unknown",
                      _contactCoinChange.length ? _contactCoinChange : @"Not recorded",
                      _contactBalanceAfter.length ? _contactBalanceAfter : @"Not recorded"];
    NSURLComponents *components = [NSURLComponents new];
    components.scheme = @"mailto";
    components.path = _contactEmail;
    components.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"subject" value:subject],
        [NSURLQueryItem queryItemWithName:@"body" value:body],
    ];
    NSURL *url = components.URL;
    if (url) [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
}

- (NSString *)friendlyFeature:(NSString *)featureKey {
    NSDictionary *featureNames = @{
        // Credit events
        @"daily_reward":          @"🎁 Daily Reward",
        @"topup":                 @"💰 Coin Top-up",
        @"subscription_renewal":  @"⭐️ Subscription",
        @"manual_grant":          @"🎁 Manual Grant",
        @"manual_reversal":       @"↩️ Manual Grant Reversal",
        @"promo":                 @"🎁 Promo",
        @"adjustment":            @"🔧 Adjustment",
        @"ez_rewards":            @"🎁 Rewards",
        @"image_refund":          @"↩️ Image Refund",
        @"refund":                @"↩️ Refund",
        // Feature spend
        @"chat_mini":       @"💬 Chat Mini",
        @"chat_standard":   @"💬 Chat Standard",
        @"chat_premium":    @"💬 Chat Premium",
        @"image":           @"🖼 Image Generation",
        @"image_low":       @"🖼 Image — Low",
        @"image_medium":    @"🖼 Image — Medium",
        @"image_high":      @"🖼 Image — High",
        @"dalle3_standard": @"🖼 DALL-E 3",
        @"dalle3_hd":       @"🖼 DALL-E 3 HD",
        @"sora_4s":         @"🎬 Sora 4s",
        @"sora_8s":         @"🎬 Sora 8s",
        @"sora_10s":        @"🎬 Sora 10s",
        @"sora_12s":        @"🎬 Sora 12s",
        @"sora_16s":        @"🎬 Sora 16s",
        @"sora_pro_4s":     @"🎬 Sora Pro 4s",
        @"sora_pro_8s":     @"🎬 Sora Pro 8s",
        @"sora_pro_10s":    @"🎬 Sora Pro 10s",
        @"sora_pro_12s":    @"🎬 Sora Pro 12s",
        @"sora_pro_16s":    @"🎬 Sora Pro 16s",
        @"tts":             @"🔊 TTS",
        @"elevenlabs_music": @"🎵 AI Music",
        @"voice_clone":     @"🎤 Voice Clone",
        @"whisper_minute":  @"🎙 Whisper",
        @"web_search":      @"🔍 Web Search",
        @"dubbing":         @"🎙 Dubbing",
        // Casino — machine names exactly as players see them, never the
        // raw brainrot_*_slots storage keys.
        @"brainrot_slots":                    @"🎰 Brainrot Classic",
        @"brainrot_penny_slots":              @"🎰 EZCoin Penny Slots",
        @"brainrot_plunder_slots":            @"🎰 Plunder Bay",
        @"brainrot_diamond_slots":            @"🎰 Diamond Deep",
        @"brainrot_golden_mandarin_slots":    @"🎰 Golden Mandarin",
        @"brainrot_lucky_gat_slots":          @"🎰 Lucky Gat",
        @"brainrot_phoenix_pavilion_slots":   @"🎰 Phoenix Pavilion",
        @"brainrot_penguin_parade_slots":     @"🎰 Penguin Parade",
        @"brainrot_starlight_odyssey_slots":  @"🎰 Starlight Odyssey",
        @"brainrot_nitro_rally_slots":        @"🎰 Nitro Rally",
        @"brainrot_midnight_foundry_slots":   @"🎰 Midnight Foundry",
        @"brainrot_safari_slots":             @"🎰 Wild Safari",
        @"brainrot_blackjack":                @"🃏 Blackjack",
        @"brainrot_roulette":                 @"🎡 Roulette",
    };
    NSString *mapped = featureNames[featureKey];
    if (mapped) return mapped;
    // Prefix families: image_<model>_<quality> and friends must never
    // render a raw model/storage identifier as the title.
    if ([featureKey hasPrefix:@"image_"])   return @"🖼 Image Generation";
    if ([featureKey hasPrefix:@"chat"])     return [featureKey containsString:@"premium"] ? @"💬 Chat Premium" : @"💬 Chat";
    if ([featureKey hasPrefix:@"dubbing"])  return @"🎙 Dubbing";
    if ([featureKey hasPrefix:@"music"] || [featureKey hasPrefix:@"song"] ||
        [featureKey containsString:@"elevenlabs_music"]) return @"🎵 AI Music";
    if ([featureKey hasPrefix:@"sound"])    return @"🔊 Sound Effects";
    if ([featureKey hasPrefix:@"sora"] || [featureKey hasPrefix:@"video_"]) return @"🎬 AI Video";
    // Unknown key: humanize it (strip storage prefixes/suffixes, spaces
    // for underscores) rather than showing the raw identifier.
    NSString *name = featureKey;
    if ([name hasPrefix:@"brainrot_"]) name = [name substringFromIndex:@"brainrot_".length];
    if ([name hasSuffix:@"_slots"])    name = [name substringToIndex:name.length - @"_slots".length];
    name = [[name stringByReplacingOccurrencesOfString:@"_" withString:@" "]
             stringByReplacingOccurrencesOfString:@"-" withString:@" "];
    return name.length ? name.capitalizedString : featureKey;
}


- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat cellWidth  = self.contentView.bounds.size.width;
    CGFloat cellHeight = self.contentView.bounds.size.height;
    CGFloat padding    = 12;
    _card.frame = CGRectMake(12, 6, cellWidth - 24, cellHeight - 12);

    CGFloat cardWidth = _card.bounds.size.width;
    CGFloat x = padding, y = padding;

    // Row 1: feature (left) + local timestamp (right). The status dot
    // used to sit in the top-right corner on top of the right-aligned
    // timestamp, clipping its last characters — it now lives next to
    // the status text on row 3, and the timestamp owns the corner.
    // Size the timestamp to its text (capped at the old fixed width) so
    // the feature name gets every point the timestamp does not need.
    CGFloat timeWidth = MIN(162, ceil([_timeLabel sizeThatFits:CGSizeMake(CGFLOAT_MAX, 18)].width));
    CGFloat timeX     = cardWidth - padding - timeWidth;
    _featureLabel.frame = CGRectMake(x, y, timeX - x - 8, 18);
    _timeLabel.frame    = CGRectMake(timeX, y, timeWidth, 18);
    y += 22;

    // Row 2: model, now full width — the email moved to its own row below
    _modelLabel.frame     = CGRectMake(x, y, cardWidth - x * 2, 14);
    y += 16;

    // Row 2b: the account email on its own full-width row, up to two lines
    // at full 13pt. Only the admin sees this screen; if the address can't
    // be read, the field is pointless.
    _userEmailLabel.frame = CGRectMake(x, y, cardWidth - x * 2, 32);
    y += 36;

    // Row 3: status text (left, unused space next to the right-aligned IP
    // label) + IP address (right-aligned). Same size/color bump as the
    // timestamp above.
    _statusDot.frame   = CGRectMake(x, y + 3, 8, 8);
    _statusLabel.frame = CGRectMake(x + 14, y, cardWidth - 224, 13);
    _ipLabel.frame      = CGRectMake(cardWidth - 190, y, 178, 16);
    y += 18;

    // Prompt / audit outcome (up to six explicit lines)
    CGFloat promptHeight = _isPennySlotAudit ? 174 : 90;
    _promptLabel.frame = CGRectMake(x, y, cardWidth - x * 2, promptHeight);
    y += promptHeight + 4;

    // "+" grant-coins button — vertically centered on the whole card, right
    // edge. Sized/positioned first so the detail rows below can be kept clear
    // of it.
    CGFloat grantSize = 32;
    CGFloat grantX    = cardWidth - padding - grantSize;
    CGFloat grantY    = (_card.bounds.size.height - grantSize) / 2.0;
    _grantButton.frame = CGRectMake(grantX, grantY, grantSize, grantSize);
    _grantButton.layer.cornerRadius = grantSize / 2.0;
    _grantButtonLabel.frame = _grantButton.bounds;

    // Detail rows stay above the financial summary at the bottom of the card,
    // and are narrowed to leave the grant button clear on the right.
    CGFloat detailWidth = grantX - 8 - x;
    _tokensLabel.frame  = CGRectMake(x, y, detailWidth, 14);
    y += 17;
    _imagesLabel.frame  = CGRectMake(x, y, detailWidth, 14);
    y += 16;

    // Error message — only populated/visible for status = "error". Sits in
    // the gap between the detail rows and the bottom financial summary.
    _errorLabel.frame = CGRectMake(x, y, cardWidth - x * 2, 30);

    // Bottom two-column financial summary:
    // left = cost efficiency over API cost; right = coin change over balance.
    CGFloat rightColumnWidth = MIN(178, cardWidth * 0.50);
    CGFloat rightColumnX     = cardWidth - padding - rightColumnWidth;
    CGFloat leftColumnWidth  = rightColumnX - x - 8;
    CGFloat bottomRowY       = _card.bounds.size.height - padding - 20;
    CGFloat topRowY          = bottomRowY - 22;

    _effLabel.frame     = CGRectMake(x, topRowY, leftColumnWidth, 20);
    _costLabel.frame    = CGRectMake(x, bottomRowY, leftColumnWidth, 20);
    _coinsLabel.frame   = CGRectMake(rightColumnX, topRowY, rightColumnWidth, 20);
    _balanceLabel.frame = CGRectMake(rightColumnX, bottomRowY, rightColumnWidth, 20);
}

+ (CGFloat)rowHeight { return 310; }
+ (CGFloat)rowHeightForRow:(NSDictionary *)row { return [row[@"feature"] isEqual:@"brainrot_penny_slots"] ? 394 : [self rowHeight]; }

@end

// ── Admin summary header view ─────────────────────────────────────────────────
// Shows aggregate stats across all users for the current filter/page set.
// Data comes from the aggregate block in get-admin-ledger mode=user response.

@interface EZAdminSummaryView : UIView
- (void)configureWithAggregate:(NSDictionary *)aggregate;
// Updates the subtitle line to show an active filter description.
// Pass nil to restore the default "N transactions loaded" text.
- (void)setFilterDescription:(nullable NSString *)filterDescription;
// Height the header needs at the given width: the purchases list is
// two lines per purchase and a long email wraps further, so the old
// fixed height clipped the last purchases. The width is a parameter
// because the caller measures before assigning the new frame, when
// bounds still holds the previous width.
- (CGFloat)neededHeightForWidth:(CGFloat)width;
@end

@implementation EZAdminSummaryView {
    UILabel *_headlineLabel;      // "🌐 All Users"
    UILabel *_subtitleLabel;      // row count, or active filter description
    UILabel *_globalEffLabel;     // cost/100 coins
    UILabel *_marginLabel;        // implied margin %
    UILabel *_circulationLabel;   // platform-wide coins in circulation (global, unfiltered)
    UILabel *_driftLabel;         // ledger-vs-balances drift warning; hidden when zero
    UILabel *_totalCoinsLabel;
    UILabel *_totalCostLabel;
    UILabel *_totalCallsLabel;
    UILabel *_totalImagesLabel;
    UILabel *_totalTokensLabel;
    UILabel *_totalUsersLabel;       // registered accounts (global, unfiltered)
    UILabel *_newUsersLabel;         // new accounts: 24h / 7d total / 7d daily average (global, unfiltered)
    UILabel *_activityEmojiLabel;    // activity columns: emoji markers (global, unfiltered)
    UILabel *_activityLabel;         // activity columns: Claims / Logins names
    UILabel *_activityPeriodsLabel;  // activity columns: 24h / 7d, right-aligned so the colons line up
    UILabel *_activityValuesLabel;   // activity columns: the counts, right-aligned so the digits line up
    UILabel *_purchasesTitleLabel;
    UILabel *_recentPurchasesLabel;  // five most recent purchases (global, unfiltered)
    NSArray<NSDictionary *> *_recentPurchaseEmails;  // @{range: NSValue, email: NSString} per tappable email
    NSInteger _lastTotalCalls;    // preserved so setFilterDescription:nil can restore the default subtitle
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    self.backgroundColor = EZBg();

    UILabel* (^makeLabel)(CGFloat, UIFontWeight, UIColor *, NSTextAlignment) =
    ^UILabel *(CGFloat size, UIFontWeight weight, UIColor *color, NSTextAlignment alignment) {
        UILabel *label       = [UILabel new];
        label.font           = [UIFont systemFontOfSize:size weight:weight];
        label.textColor      = color;
        label.textAlignment  = alignment;
        label.numberOfLines  = 2;
        label.adjustsFontSizeToFitWidth = YES;
        label.minimumScaleFactor        = 0.7;
        [self addSubview:label];
        return label;
    };

    _headlineLabel   = makeLabel(26, UIFontWeightBold,    EZGold(),                              NSTextAlignmentCenter);
    _subtitleLabel   = makeLabel(12, UIFontWeightRegular, EZMuted(),                             NSTextAlignmentCenter);
    _globalEffLabel  = makeLabel(20, UIFontWeightBold,    [UIColor systemGreenColor],            NSTextAlignmentCenter);
    _marginLabel     = makeLabel(12, UIFontWeightRegular, [UIColor colorWithWhite:0.6 alpha:1],  NSTextAlignmentCenter);
    _circulationLabel= makeLabel(17, UIFontWeightSemibold,[UIColor whiteColor],                  NSTextAlignmentCenter);
    _driftLabel      = makeLabel(11, UIFontWeightRegular, [UIColor systemRedColor],              NSTextAlignmentCenter);
    _totalCoinsLabel = makeLabel(12, UIFontWeightMedium,  [UIColor colorWithWhite:0.75 alpha:1], NSTextAlignmentCenter);
    _totalCostLabel  = makeLabel(12, UIFontWeightMedium,  [UIColor colorWithWhite:0.75 alpha:1], NSTextAlignmentCenter);
    _totalCallsLabel = makeLabel(12, UIFontWeightMedium,  [UIColor colorWithWhite:0.75 alpha:1], NSTextAlignmentCenter);
    _totalImagesLabel= makeLabel(12, UIFontWeightMedium,  [UIColor colorWithWhite:0.75 alpha:1], NSTextAlignmentCenter);
    _totalTokensLabel= makeLabel(12, UIFontWeightMedium,  [UIColor colorWithWhite:0.75 alpha:1], NSTextAlignmentCenter);

    _totalUsersLabel     = makeLabel(15, UIFontWeightSemibold, [UIColor whiteColor],                 NSTextAlignmentCenter);
    _newUsersLabel       = makeLabel(13.5, UIFontWeightMedium, [UIColor colorWithWhite:0.85 alpha:1], NSTextAlignmentCenter);
    _activityEmojiLabel   = makeLabel(14.5, UIFontWeightRegular, [UIColor whiteColor], NSTextAlignmentLeft);
    _activityEmojiLabel.numberOfLines = 5;
    _activityLabel        = makeLabel(14.5, UIFontWeightMedium, [UIColor colorWithWhite:0.85 alpha:1], NSTextAlignmentLeft);
    _activityLabel.numberOfLines = 5;
    _activityPeriodsLabel = makeLabel(14.5, UIFontWeightMedium, [UIColor colorWithWhite:0.85 alpha:1], NSTextAlignmentRight);
    _activityPeriodsLabel.numberOfLines = 5;
    _activityValuesLabel  = makeLabel(14.5, UIFontWeightSemibold, [UIColor whiteColor], NSTextAlignmentRight);
    _activityValuesLabel.numberOfLines = 5;
    _purchasesTitleLabel = makeLabel(12, UIFontWeightSemibold, EZMuted(),                            NSTextAlignmentCenter);
    _purchasesTitleLabel.text = NSLocalizedString(@"EZLedger.RecentPurchases", nil);
    _recentPurchasesLabel = makeLabel(12, UIFontWeightRegular, [UIColor colorWithWhite:0.85 alpha:1], NSTextAlignmentLeft);
    _recentPurchasesLabel.numberOfLines = 0;
    _recentPurchasesLabel.adjustsFontSizeToFitWidth = NO;
    _recentPurchasesLabel.lineBreakMode = NSLineBreakByWordWrapping;
    // Emails are styled as links, so they must act like the ledger rows:
    // single tap copies the tapped address (with toast), double tap
    // opens mail. The single tap waits for the double tap to fail.
    _recentPurchasesLabel.userInteractionEnabled = YES;
    _recentPurchasesLabel.accessibilityHint = NSLocalizedString(@"EZLedger.TapEmailToCopyHint", nil);
    UITapGestureRecognizer *purchaseEmailSingleTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(copyRecentPurchaseEmailTapped:)];
    purchaseEmailSingleTap.numberOfTapsRequired = 1;
    UITapGestureRecognizer *purchaseEmailDoubleTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(mailRecentPurchaseEmailTapped:)];
    purchaseEmailDoubleTap.numberOfTapsRequired = 2;
    [purchaseEmailSingleTap requireGestureRecognizerToFail:purchaseEmailDoubleTap];
    [_recentPurchasesLabel addGestureRecognizer:purchaseEmailSingleTap];
    [_recentPurchasesLabel addGestureRecognizer:purchaseEmailDoubleTap];

    _driftLabel.hidden = YES;   // shown only when ledger and live balances disagree

    // Gold divider line (above the per-call stats)
    UIView *divider = [UIView new];
    divider.backgroundColor = [[EZTheme goldColor] colorWithAlphaComponent:0.25];
    divider.tag = 99;
    [self addSubview:divider];

    // Second divider, between margin and the circulation total
    UIView *circulationDivider = [UIView new];
    circulationDivider.backgroundColor = [[EZTheme goldColor] colorWithAlphaComponent:0.15];
    circulationDivider.tag = 100;
    [self addSubview:circulationDivider];

    // Third divider, above the recent purchases list
    UIView *purchasesDivider = [UIView new];
    purchasesDivider.backgroundColor = [[EZTheme goldColor] colorWithAlphaComponent:0.15];
    purchasesDivider.tag = 101;
    [self addSubview:purchasesDivider];

    return self;
}

- (void)configureWithAggregate:(NSDictionary *)aggregate {
    _headlineLabel.text = NSLocalizedString(@"EZLedger.AllUsers", nil);

    // get-admin-ledger mode=user uses different aggregate keys than get-usage-log:
    //   total_coins  (not total_coins_charged)
    //   total_input_tokens + total_output_tokens  (not total_tokens)
    //   implied_margin_pct  (computed server-side, not client-side)
    NSInteger totalCalls    = [aggregate[@"total_calls"]          integerValue];
    NSInteger totalCoins    = [aggregate[@"total_coins"]          integerValue];
    double    totalCostUsd  = [aggregate[@"total_api_cost_usd"]   doubleValue];
    NSInteger totalImages   = [aggregate[@"total_images"]         integerValue];
    NSInteger inputTokens   = [aggregate[@"total_input_tokens"]   integerValue];
    NSInteger outputTokens  = [aggregate[@"total_output_tokens"]  integerValue];
    NSInteger totalTokens   = inputTokens + outputTokens;

    _subtitleLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZLedger.LdTransactionsLoaded", nil), formattedCoinCount(totalCalls)];
    _lastTotalCalls     = totalCalls;

    // Efficiency and margin — prefer server-computed values from the response
    id costPer100Value  = aggregate[@"cost_per_100_coins"];
    id marginPctValue   = aggregate[@"implied_margin_pct"];

    if (costPer100Value && ![costPer100Value isKindOfClass:[NSNull class]]) {
        double costPer100          = [costPer100Value doubleValue];
        _globalEffLabel.text       = [NSString stringWithFormat:NSLocalizedString(@"EZLedger.4f100Coins", nil), costPer100];
        _globalEffLabel.textColor  = efficiencyColor(costPer100);

        double marginPct = (marginPctValue && ![marginPctValue isKindOfClass:[NSNull class]])
            ? [marginPctValue doubleValue]
            : (totalCoins > 0 ? (totalCoins * 0.0100 - totalCostUsd) / (totalCoins * 0.0100) * 100 : 0);

        _marginLabel.text      = [NSString stringWithFormat:
            @"Implied margin: %.1f%%   |   Breakeven: $%.2f–$%.2f",
            marginPct, kBreakevenBest, kBreakevenWorst];
        _marginLabel.textColor = marginPct >= 0
            ? [UIColor systemGreenColor] : [UIColor systemRedColor];
    } else {
        _globalEffLabel.text = NSLocalizedString(@"EZLedger.NoCostDataYet", nil);
        _marginLabel.text    = @"";
    }

    _totalCoinsLabel.text  = [NSString stringWithFormat:NSLocalizedString(@"EZLedger.CoinsUsedNLd", nil),  formattedCoinCount(totalCoins)];
    _totalCostLabel.text   = [NSString stringWithFormat:NSLocalizedString(@"EZLedger.ApiCostN4f", nil),  totalCostUsd];
    _totalCallsLabel.text  = [NSString stringWithFormat:NSLocalizedString(@"EZLedger.CallsNLd", nil),       formattedCoinCount(totalCalls)];
    _totalImagesLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZLedger.ImagesNLd", nil),      formattedCoinCount(totalImages)];
    _totalTokensLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZLedger.TokensNLd", nil),      formattedCoinCount(totalTokens)];

    // Platform-wide circulation — global and unfiltered, unlike everything
    // above. See get-admin-ledger's comment on the global_* aggregate keys.
    NSInteger globalCirculating = [aggregate[@"global_total_circulating"] integerValue];
    NSInteger globalBalances    = [aggregate[@"global_total_balances"]    integerValue];
    NSInteger drift              = [aggregate[@"global_circulation_drift"] integerValue];

    _circulationLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZLedger.CoinsInCirculation", nil),
                               formattedCoinCount(globalCirculating)];

    if (drift != 0) {
        // Ledger total (credits − debits) disagrees with the actual sum of
        // every live balance. Either a coin-mutating path changed a balance
        // without logging a matching coin_transactions row, or something
        // outside the edge functions touched a balance directly — exactly
        // the kind of thing this metric exists to catch.
        _driftLabel.hidden = NO;
        _driftLabel.text   = [NSString stringWithFormat:
            @"⚠️ Drift: %@%@ coins — live balances total %@",
            drift > 0 ? @"+" : @"−", formattedCoinCount(ABS(drift)), formattedCoinCount(globalBalances)];
    } else {
        _driftLabel.hidden = YES;
        _driftLabel.text   = @"";
    }

    // Registered accounts — global and unfiltered, like circulation above.
    if (aggregate[@"total_users"]) {
        _totalUsersLabel.hidden = NO;
        _totalUsersLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZLedger.TotalUsers", nil),
                                 formattedCoinCount([aggregate[@"total_users"] integerValue])];
    } else {
        _totalUsersLabel.hidden = YES;
    }

    // New accounts over the same windows (server counts them in the
    // total_users listUsers pass; the 7-day average is per day).
    if (aggregate[@"new_users_24h"]) {
        _newUsersLabel.hidden = NO;
        _newUsersLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZLedger.NewUsersIn24hIn7d", nil),
                               formattedCoinCount([aggregate[@"new_users_24h"] integerValue]),
                               formattedCoinCount([aggregate[@"new_users_7d_total"] integerValue]),
                               [aggregate[@"new_users_7d_avg"] doubleValue]];
    } else {
        _newUsersLabel.hidden = YES;
    }

    // Activity snapshot — claims redeemed and unique sign-ins over the
    // last 24 hours and 7 days (global and unfiltered, like the totals
    // above; the server counts them in get-admin-ledger's aggregate).
    if (aggregate[@"claims_24h"]) {
        _activityEmojiLabel.text = @"🎁\n\n\n🔑\n";
        _activityLabel.text = NSLocalizedString(@"EZLedger.ClaimsNclaimsNNloginsNlogins", nil);
        _activityPeriodsLabel.text = @"24h:\n7d:\n\n24h:\n7d:";
        _activityValuesLabel.text = [NSString stringWithFormat:
            @"%@\n%@\n\n%@\n%@",
            formattedCoinCount([aggregate[@"claims_24h"] integerValue]),
            formattedCoinCount([aggregate[@"claims_7d"]  integerValue]),
            formattedCoinCount([aggregate[@"logins_24h"] integerValue]),
            formattedCoinCount([aggregate[@"logins_7d"]  integerValue])];
    } else {
        _activityEmojiLabel.text = @"";
        _activityLabel.text = @"";
        _activityPeriodsLabel.text = @"";
        _activityValuesLabel.text = @"";
    }

    // The five most recent purchases (top-ups and subscription grants),
    // newest first, from the server's recent_purchases block.
    NSArray *purchases = [aggregate[@"recent_purchases"] isKindOfClass:NSArray.class]
        ? aggregate[@"recent_purchases"] : @[];
    if (purchases.count) {
        NSISO8601DateFormatter *parser = [NSISO8601DateFormatter new];
        parser.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
        NSDateFormatter *printer = [NSDateFormatter new];
        printer.dateFormat = @"MMM d, h:mm a";
        NSMutableAttributedString *purchasesText = [NSMutableAttributedString new];
        NSMutableArray<NSDictionary *> *purchaseEmails = [NSMutableArray new];
        NSDictionary<NSAttributedStringKey, id> *baseAttributes = @{
            NSFontAttributeName: [UIFont systemFontOfSize:12 weight:UIFontWeightRegular],
            NSForegroundColorAttributeName: [UIColor colorWithWhite:0.85 alpha:1],
        };
        for (NSDictionary *purchase in purchases) {
            if (![purchase isKindOfClass:NSDictionary.class]) continue;
            NSString *email = [purchase[@"email"] isKindOfClass:NSString.class] ? purchase[@"email"] : @"";
            NSString *what = @"Top-up";
            if ([purchase[@"feature"] isEqual:@"subscription_renewal"]) {
                NSString *desc = [purchase[@"description"] isKindOfClass:NSString.class] ? purchase[@"description"] : @"";
                NSRange planMark = [desc rangeOfString:@" plan —"];
                what = (planMark.location != NSNotFound && planMark.location > 0)
                    ? [desc substringToIndex:planMark.location] : @"Subscription";
            }
            NSString *stamp = [purchase[@"created_at"] isKindOfClass:NSString.class] ? purchase[@"created_at"] : @"";
            NSDate *when = [parser dateFromString:stamp];
            if (!when) {
                parser.formatOptions = NSISO8601DateFormatWithInternetDateTime;
                when = [parser dateFromString:stamp];
            }
            // Two lines per purchase — email on its own line, details
            // indented below — so a long address can never push the
            // line past the label's edge and clip.
            if (purchasesText.length) {
                [purchasesText appendAttributedString:[[NSAttributedString alloc]
                    initWithString:@"\n" attributes:baseAttributes]];
            }
            BOOL hasEmail = [email containsString:@"@"] && ![email containsString:@" "];
            if (hasEmail) {
                [purchaseEmails addObject:@{
                    @"range": [NSValue valueWithRange:NSMakeRange(purchasesText.length, email.length)],
                    @"email": email,
                }];
            }
            [purchasesText appendAttributedString:[[NSAttributedString alloc]
                initWithString:email.length ? email : @"(unknown)"
                    attributes:hasEmail ? EZLedgerEmailLinkAttributes(12) : baseAttributes]];
            [purchasesText appendAttributedString:[[NSAttributedString alloc]
                initWithString:[NSString stringWithFormat:@"\n    %@ coins · %@ · %@",
                                formattedCoinCount([purchase[@"amount"] respondsToSelector:@selector(integerValue)]
                                    ? [purchase[@"amount"] integerValue] : 0),
                                what, when ? [printer stringFromDate:when] : @""]
                    attributes:baseAttributes]];
        }
        _recentPurchasesLabel.attributedText = purchasesText;
        _recentPurchaseEmails = [purchaseEmails copy];
    } else {
        _recentPurchaseEmails = @[];
        _recentPurchasesLabel.attributedText = nil;
        _recentPurchasesLabel.text = NSLocalizedString(@"EZLedger.NoPurchasesYet", nil);
    }
}

// Which recent-purchase email (if any) sits under a tap point in the
// purchases label. Hit-tests the laid-out attributed text so only the
// blue underlined address itself is tappable, not the details line.
- (NSString *)recentPurchaseEmailAtPoint:(CGPoint)point {
    NSAttributedString *text = _recentPurchasesLabel.attributedText;
    if (!text.length || !_recentPurchaseEmails.count) return nil;
    NSTextStorage *storage = [[NSTextStorage alloc] initWithAttributedString:text];
    NSLayoutManager *layoutManager = [NSLayoutManager new];
    NSTextContainer *container = [[NSTextContainer alloc]
        initWithSize:_recentPurchasesLabel.bounds.size];
    container.lineFragmentPadding = 0;
    container.lineBreakMode = _recentPurchasesLabel.lineBreakMode;
    [layoutManager addTextContainer:container];
    [storage addLayoutManager:layoutManager];
    [layoutManager ensureLayoutForTextContainer:container];
    // UILabel centers its text vertically when the frame is taller.
    CGFloat textHeight = [layoutManager usedRectForTextContainer:container].size.height;
    CGPoint adjusted = CGPointMake(point.x,
        point.y - MAX(0, (_recentPurchasesLabel.bounds.size.height - textHeight) / 2));
    NSUInteger index = [layoutManager characterIndexForPoint:adjusted
                                              inTextContainer:container
                     fractionOfDistanceBetweenInsertionPoints:NULL];
    for (NSDictionary *entry in _recentPurchaseEmails) {
        NSRange range = [entry[@"range"] rangeValue];
        if (!NSLocationInRange(index, range)) continue;
        NSRange glyphRange = [layoutManager glyphRangeForCharacterRange:range
                                                       actualCharacterRange:NULL];
        CGRect emailRect = [layoutManager boundingRectForGlyphRange:glyphRange
                                                    inTextContainer:container];
        // A little vertical slack so the 12pt line is an easy target.
        if (CGRectContainsPoint(CGRectInset(emailRect, -4, -4), adjusted)) {
            return entry[@"email"];
        }
    }
    return nil;
}

// Single tap on a recent-purchase email — copies just that address,
// same toast as tapping an email on a ledger row.
- (void)copyRecentPurchaseEmailTapped:(UITapGestureRecognizer *)gesture {
    NSString *email = [self recentPurchaseEmailAtPoint:
        [gesture locationInView:_recentPurchasesLabel]];
    if (!email.length) return;
    [UIPasteboard generalPasteboard].string = email;
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc]
        initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];
    UIColor *originalColor = _recentPurchasesLabel.backgroundColor;
    [UIView animateWithDuration:0.10 animations:^{
        self->_recentPurchasesLabel.backgroundColor =
            [[EZTheme goldColor] colorWithAlphaComponent:0.30];
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.22 animations:^{
            self->_recentPurchasesLabel.backgroundColor = originalColor;
        }];
    }];
    EZLedgerShowCopiedToast(NSLocalizedString(@"EZLedger.EmailCopied", nil), self.window);
}

// Double tap on a recent-purchase email — opens mail to that buyer,
// matching the double-tap behavior on ledger rows.
- (void)mailRecentPurchaseEmailTapped:(UITapGestureRecognizer *)gesture {
    NSString *email = [self recentPurchaseEmailAtPoint:
        [gesture locationInView:_recentPurchasesLabel]];
    if (!email.length) return;
    NSURLComponents *components = [NSURLComponents new];
    components.scheme = @"mailto";
    components.path = email;
    components.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"subject"
                                    value:@"EZCompleteAI — about your purchase"],
        [NSURLQueryItem queryItemWithName:@"body"
                                    value:@"Hi,\n\nI'm following up about your recent purchase in EZCompleteAI.\n\nBest,"],
    ];
    NSURL *url = components.URL;
    if (url) [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
}

// Updates the subtitle to show which filter is currently active.
// Pass nil to restore the default "N transactions loaded" text.
- (void)setFilterDescription:(NSString *)filterDescription {
    if (filterDescription.length > 0) {
        _subtitleLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZLedger.Filter", nil), filterDescription];
    } else {
        _subtitleLabel.text = [NSString stringWithFormat:NSLocalizedString(@"EZLedger.LdTransactionsLoaded", nil), formattedCoinCount(_lastTotalCalls)];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat viewWidth = self.bounds.size.width;
    CGFloat padding   = 16;

    _headlineLabel.frame  = CGRectMake(0, 14, viewWidth, 34);
    _subtitleLabel.frame  = CGRectMake(0, 50, viewWidth, 18);

    UIView *divider = [self viewWithTag:99];
    divider.frame = CGRectMake(padding * 2, 74, viewWidth - padding * 4, 0.5);

    _globalEffLabel.frame = CGRectMake(0, 82, viewWidth, 28);
    _marginLabel.frame    = CGRectMake(padding, 112, viewWidth - padding * 2, 30);

    UIView *circulationDivider = [self viewWithTag:100];
    circulationDivider.frame = CGRectMake(padding * 2, 144, viewWidth - padding * 4, 0.5);

    _circulationLabel.frame = CGRectMake(0, 150, viewWidth, 22);
    _driftLabel.frame       = CGRectMake(padding, 172, viewWidth - padding * 2, 14);

    _totalUsersLabel.frame = CGRectMake(0, 190, viewWidth, 22);
    _newUsersLabel.frame   = CGRectMake(0, 214, viewWidth, 20);
    CGFloat activityX = (viewWidth - 188) / 2;
    _activityEmojiLabel.frame   = CGRectMake(activityX, 238, 24, 90);
    _activityLabel.frame        = CGRectMake(activityX + 26, 238, 54, 90);
    _activityPeriodsLabel.frame = CGRectMake(activityX + 88, 238, 34, 90);
    _activityValuesLabel.frame  = CGRectMake(activityX + 130, 238, 58, 90);

    CGFloat columnWidth = viewWidth / 5;
    NSArray *statLabels = @[_totalCoinsLabel, _totalCostLabel, _totalCallsLabel,
                            _totalImagesLabel, _totalTokensLabel];
    for (NSInteger i = 0; i < (NSInteger)statLabels.count; i++) {
        ((UILabel *)statLabels[(NSUInteger)i]).frame =
            CGRectMake(columnWidth * i, 336, columnWidth, 36);
    }

    UIView *purchasesDivider = [self viewWithTag:101];
    purchasesDivider.frame = CGRectMake(padding * 2, 380, viewWidth - padding * 4, 0.5);

    _purchasesTitleLabel.frame  = CGRectMake(padding, 386, viewWidth - padding * 2, 16);
    _recentPurchasesLabel.frame = CGRectMake(padding + 4, 406, viewWidth - (padding + 4) * 2,
                                             MAX(154, self.bounds.size.height - 406 - 8));
}

+ (CGFloat)height { return 568; }

- (CGFloat)neededHeightForWidth:(CGFloat)width {
    // Measure at the label's real width (padding 16 + 4 on each side)
    // and with its attributed text: purchase emails are semibold link
    // styling, wider than the label's regular font, so measuring the
    // plain text 8pt wider than the label could still clip a purchase
    // whose email wraps only as drawn.
    CGFloat labelWidth = width - 40;
    NSAttributedString *text = _recentPurchasesLabel.attributedText;
    if (labelWidth <= 0 || text.length == 0) return [EZAdminSummaryView height];
    CGRect measured = [text
        boundingRectWithSize:CGSizeMake(labelWidth, CGFLOAT_MAX)
                     options:NSStringDrawingUsesLineFragmentOrigin
                     context:nil];
    return MAX([EZAdminSummaryView height], 406 + ceil(measured.size.height) + 8);
}

@end

// ── Main VC ───────────────────────────────────────────────────────────────────

@interface EZCoinLedgerViewController () <UITableViewDelegate, UITableViewDataSource, UISearchBarDelegate>
@property (nonatomic, strong) UILabel                *titleLabel;
@property (nonatomic, strong) UITableView            *tableView;
@property (nonatomic, strong) UISearchBar            *searchBar;
@property (nonatomic, strong) EZAdminSummaryView     *summaryView;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *rows;
@property (nonatomic, strong) NSArray<NSDictionary *> *filteredRows;   // self.rows after activeStatusFilter is applied
@property (nonatomic, strong) NSString               *activeStatusFilter; // nil/"all", "completed", "pending", "error"
@property (nonatomic, strong) NSDictionary           *aggregate;
@property (nonatomic, assign) BOOL                    loading;
@property (nonatomic, assign) BOOL                    hasMore;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UILabel                *emptyLabel;
@property (nonatomic, strong) NSString               *adminSecret;   // from NSUserDefaults
@property (nonatomic, strong) NSString               *activeSearchQuery;  // nil = no filter
@property (nonatomic, strong) NSTimer                *searchDebounceTimer;
@property (nonatomic, strong) UIBarButtonItem        *exportButton;
@property (nonatomic, strong) UIBarButtonItem        *excludeButton;
@property (nonatomic, assign) BOOL                    excludesFeature;
@property (nonatomic, assign) NSInteger               fetchGeneration;
@property (nonatomic, strong) NSURLSessionDataTask   *currentFetchTask;
@end

@implementation EZCoinLedgerViewController

static NSInteger const kPageSize = 50;

- (void)viewDidLoad {
    [super viewDidLoad];
    // No nav-bar title: close + Export/Exclude/refresh squeezed it to
    // "Admi…". The title gets a full-width header row above the search
    // bar instead (see setupTable), wrapping at full size if a locale
    // runs long.
    self.title = nil;
    self.view.backgroundColor = EZBg();
    self.rows    = [NSMutableArray array];
    self.hasMore = YES;
    self.loading = NO;

    // Load stored admin secret — never prompts on its own; fetchPage triggers the prompt
    self.adminSecret = [[NSUserDefaults standardUserDefaults] stringForKey:kAdminSecretUDKey];

    [self styleNav];
    [self setupTable];
    [self fetchPage:0];
}

- (void)styleNav {
    UINavigationBarAppearance *navAppearance = [UINavigationBarAppearance new];
    [navAppearance configureWithOpaqueBackground];
    navAppearance.backgroundColor       = EZBg();
    navAppearance.titleTextAttributes   = @{
        NSForegroundColorAttributeName: [UIColor whiteColor],
        NSFontAttributeName:            [UIFont boldSystemFontOfSize:17],
    };
    self.navigationController.navigationBar.standardAppearance   = navAppearance;
    self.navigationController.navigationBar.scrollEdgeAppearance = navAppearance;
    self.navigationController.navigationBar.tintColor            = EZGold();

    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemClose
                             target:self
                             action:@selector(closeTapped)];
    self.navigationItem.leftBarButtonItem.tintColor = [UIColor colorWithWhite:0.6 alpha:1];

    self.exportButton = [[UIBarButtonItem alloc]
        initWithTitle:NSLocalizedString(@"EZGallery.Export", nil)
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(exportButtonTapped)];
    self.exportButton.tintColor = EZGold();

    self.excludeButton = [[UIBarButtonItem alloc]
        initWithTitle:NSLocalizedString(@"EZLedger.ExcludingOff", nil)
                style:UIBarButtonItemStylePlain
               target:self
               action:@selector(excludeButtonTapped)];
    [self updateExcludeButtonAppearance];

    UIBarButtonItem *refreshButton = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                             target:self
                             action:@selector(refreshTapped)];

    // These controls exist only in the DEBUG/admin controller.
    self.navigationItem.rightBarButtonItems = @[self.exportButton, self.excludeButton, refreshButton];
}

- (void)setupTable {
    // ── Search bar ────────────────────────────────────────────────────────────
    // Floats at the top of the view, above the table. Does not scroll away.
    // A complete email address opens that account's complete timeline, from
    // signup through its latest transaction. Anything else filters by feature
    // name (case-insensitive substring, e.g. "tts", "chat", "image").
    // Fetches are debounced 0.4s after the last keystroke to avoid hammering
    // the server on every character. Clearing the field instantly resets.
    self.searchBar                    = [UISearchBar new];
    self.searchBar.placeholder        = NSLocalizedString(@"EZLedger.EmailOrFeaturesSeparatedByCommas", nil);
    self.searchBar.searchBarStyle     = UISearchBarStyleMinimal;
    self.searchBar.barStyle           = UIBarStyleBlack;
    self.searchBar.tintColor          = EZGold();
    self.searchBar.returnKeyType      = UIReturnKeySearch;
    self.searchBar.autocorrectionType = UITextAutocorrectionTypeNo;
    self.searchBar.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.searchBar.translatesAutoresizingMaskIntoConstraints = NO;
    self.searchBar.delegate           = self;
    EZInstallKeyboardDoneBar(self.searchBar.searchTextField);

    // Status filter — uses the search bar's built-in scope bar rather than a
    // separate control. Filters client-side over whatever rows are already
    // loaded (see activeStatusFilter / refreshFilteredRows).
    self.searchBar.scopeButtonTitles = @[NSLocalizedString(@"EZLedger.All", nil), NSLocalizedString(@"EZLedger.Completed07CA", nil), NSLocalizedString(@"EZLedger.Pending2D13", nil), NSLocalizedString(@"EZLedger.Error902B", nil)];
    self.searchBar.showsScopeBar     = YES;
    self.searchBar.selectedScopeButtonIndex = 0;

    [self.view addSubview:self.searchBar];

    // Full-width title row — never squeezed between nav-bar buttons.
    self.titleLabel = [UILabel new];
    self.titleLabel.text = NSLocalizedString(@"EZLedger.AdminLedger", nil);
    self.titleLabel.font = [UIFont boldSystemFontOfSize:22];
    self.titleLabel.textColor = [UIColor whiteColor];
    self.titleLabel.textAlignment = NSTextAlignmentCenter;
    self.titleLabel.numberOfLines = 2;
    self.titleLabel.adjustsFontSizeToFitWidth = NO;
    self.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
    self.titleLabel.accessibilityTraits |= UIAccessibilityTraitHeader;
    self.titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.titleLabel];

    // ── Summary view (scrolls as tableHeaderView) ─────────────────────────────
    self.summaryView = [EZAdminSummaryView new];
    self.summaryView.frame = CGRectMake(0, 0,
        self.view.bounds.size.width, [EZAdminSummaryView height]);

    // ── Table view ────────────────────────────────────────────────────────────
    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero
                                                  style:UITableViewStylePlain];
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.backgroundColor     = EZBg();
    self.tableView.separatorStyle      = UITableViewCellSeparatorStyleNone;
    self.tableView.tableHeaderView     = self.summaryView;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    self.tableView.delegate            = self;
    self.tableView.dataSource          = self;
    self.tableView.rowHeight           = [EZAdminLedgerCell rowHeight];
    [self.tableView registerClass:[EZAdminLedgerCell class]
           forCellReuseIdentifier:kLedgerCellID];
    [self.view addSubview:self.tableView];

    // ── Layout — search bar pinned to safe area top, table fills the rest ─────
    UILayoutGuide *safeArea = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.titleLabel.topAnchor     constraintEqualToAnchor:safeArea.topAnchor constant:6],
        [self.titleLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [self.titleLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],

        [self.searchBar.topAnchor      constraintEqualToAnchor:self.titleLabel.bottomAnchor constant:4],
        [self.searchBar.leadingAnchor  constraintEqualToAnchor:self.view.leadingAnchor],
        [self.searchBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],

        [self.tableView.topAnchor      constraintEqualToAnchor:self.searchBar.bottomAnchor],
        [self.tableView.leadingAnchor  constraintEqualToAnchor:self.view.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.tableView.bottomAnchor   constraintEqualToAnchor:self.view.bottomAnchor],
    ]];

    // ── Spinner ───────────────────────────────────────────────────────────────
    self.spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.color            = EZGold();
    self.spinner.hidesWhenStopped = YES;
    self.spinner.center           = self.view.center;
    [self.view addSubview:self.spinner];

    // ── Empty state label ─────────────────────────────────────────────────────
    self.emptyLabel               = [UILabel new];
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.text          = NSLocalizedString(@"EZLedger.NoTransactionsFound", nil);
    self.emptyLabel.textColor     = EZMuted();
    self.emptyLabel.font          = [UIFont systemFontOfSize:15];
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.hidden        = YES;
    self.emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.emptyLabel];
    [NSLayoutConstraint activateConstraints:@[
        [self.emptyLabel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.emptyLabel.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [self.emptyLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:32],
        [self.emptyLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-32],
    ]];
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    CGFloat width = self.view.bounds.size.width;
    if (width <= 0) return;
    CGRect frame = self.summaryView.frame;
    frame.size.width = width;
    frame.size.height = [self.summaryView neededHeightForWidth:width];
    if (fabs(self.summaryView.frame.size.width - frame.size.width) > 0.5 ||
        fabs(self.summaryView.frame.size.height - frame.size.height) > 0.5) {
        self.summaryView.frame = frame;
        self.tableView.tableHeaderView = self.summaryView;
    }
}

// ── Admin secret prompt ───────────────────────────────────────────────────────
// The ADMIN_SECRET is never hardcoded. It is entered once here, stored in
// NSUserDefaults, and reused on every subsequent fetch. A 403 from the server
// clears the stored value and re-triggers this prompt.

- (void)promptForAdminSecretThenFetchPage:(NSInteger)offset {
    UIAlertController *secretAlert = [UIAlertController
        alertControllerWithTitle:NSLocalizedString(@"EZLedger.AdminSecretRequired", nil)
                         message:NSLocalizedString(@"EZLedger.EnterTheAdminSecretValueFrom", nil)
                  preferredStyle:UIAlertControllerStyleAlert];

    [secretAlert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        EZInstallKeyboardDoneBar(textField);
        textField.placeholder    = @"ADMIN_SECRET";
        textField.secureTextEntry = YES;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
    }];

    [secretAlert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZLedger.Cancel", nil)
                                                    style:UIAlertActionStyleCancel
                                                  handler:nil]];

    [secretAlert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZLedger.Continue", nil)
                                                    style:UIAlertActionStyleDefault
                                                  handler:^(UIAlertAction *action) {
        NSString *enteredSecret = secretAlert.textFields.firstObject.text;
        if (!enteredSecret.length) return;

        self.adminSecret = enteredSecret;
        [[NSUserDefaults standardUserDefaults] setObject:enteredSecret
                                                  forKey:kAdminSecretUDKey];
        [self fetchPage:offset];
    }]];

    [self presentViewController:secretAlert animated:YES completion:nil];
}

// ── Fetch ─────────────────────────────────────────────────────────────────────

- (void)fetchPage:(NSInteger)offset {
    // Never drop a fetch because one is already in flight: toggling
    // Exclude (or typing, refreshing) during a load used to return
    // here silently, then the stale completion overwrote the table
    // with the previous query's rows under the new filter label —
    // Exclude looked inverted or intermittent depending on timing.
    // Each fetch supersedes the last: cancel it and ignore any
    // completion whose generation is no longer current.
    NSInteger generation = ++self.fetchGeneration;
    [self.currentFetchTask cancel];
    self.currentFetchTask = nil;

    // Prompt for admin secret if not yet stored
    if (!self.adminSecret.length) {
        [self promptForAdminSecretThenFetchPage:offset];
        return;
    }

    self.loading = YES;
    if (offset == 0) [self.spinner startAnimating];

    NSString *token = [EZAuthManager shared].accessToken;
    if (!token) {
        [self.spinner stopAnimating];
        self.loading = NO;
        return;
    }

    NSString *urlString = [NSString stringWithFormat:
        @"%@%@?mode=user&limit=%ld&offset=%ld",
        kAdminLedgerBase, kAdminLedgerPath, (long)kPageSize, (long)offset];
    urlString = [urlString stringByAppendingString:[self activeFilterQueryString]];

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:urlString]];
    request.timeoutInterval = 20;
    [request setValue:[NSString stringWithFormat:@"Bearer %@", token]
   forHTTPHeaderField:@"Authorization"];
    [request setValue:self.adminSecret
   forHTTPHeaderField:@"x-admin-secret"];

    self.currentFetchTask = [[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.fetchGeneration) return; // superseded
            self.currentFetchTask = nil;
            [self.spinner stopAnimating];
            self.loading = NO;

            NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;

            // Wrong secret — clear stored value and prompt again
            if (httpResponse.statusCode == 403) {
                self.adminSecret = nil;
                [[NSUserDefaults standardUserDefaults] removeObjectForKey:kAdminSecretUDKey];
                [self promptForAdminSecretThenFetchPage:offset];
                return;
            }

            if (error || !data) return;

            NSDictionary *json     = [NSJSONSerialization JSONObjectWithData:data
                                                                     options:0
                                                                       error:nil];
            NSArray      *newRows  = json[@"rows"];
            NSDictionary *agg      = json[@"aggregate"];

            if (offset == 0) [self.rows removeAllObjects];

            if ([newRows isKindOfClass:[NSArray class]]) {
                [self.rows addObjectsFromArray:newRows];
                NSNumber *serverHasMore = [json[@"has_more"] isKindOfClass:[NSNumber class]]
                    ? json[@"has_more"] : nil;
                self.hasMore = serverHasMore ? serverHasMore.boolValue
                    : ((NSInteger)newRows.count == kPageSize);
            }

            if ([agg isKindOfClass:[NSDictionary class]]) {
                self.aggregate = agg;
                [self.summaryView configureWithAggregate:agg];
                [self.view setNeedsLayout]; // purchases list may need a taller header
            }

            // Recomputes filteredRows, reloads the table, and sets the
            // subtitle/empty-state text (covers both search + status filter).
            [self refreshFilteredRows];
        });
    }];
    [self.currentFetchTask resume];
}

// ── Grant coins ───────────────────────────────────────────────────────────────
// Triggered by double-tapping the "+" on a ledger card. Two steps: first
// collect the amount + reason (with the account's email shown prominently so
// an admin doesn't credit the wrong person), then a second confirmation that
// restates exactly what's about to happen before anything is sent.
//
// NOTE: performGrantCoinsForUserId:email:amount:reason: posts to
// kGrantCoinsPath, a placeholder — point it at your real grant edge function
// and adjust the request body to match its expected payload.

- (void)presentGrantCoinsSheetForUserId:(NSString *)userId email:(NSString *)email {
    NSString *displayEmail = email.length ? email : (userId.length ? userId : @"(unknown account)");
    UIAlertController *choice = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"EZLedger.ManualCoinAdjustment", nil)
                                                                     message:[NSString stringWithFormat:NSLocalizedString(@"EZLedger.Account", nil), displayEmail]
                                                              preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [choice addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZLedger.GrantCoins", nil)
                                                style:UIAlertActionStyleDefault
                                              handler:^(__unused UIAlertAction *action) {
        [weakSelf presentCoinAdjustmentSheetForUserId:userId email:email reversal:NO];
    }]];
    [choice addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZLedger.ReversePreviousGrant", nil)
                                                style:UIAlertActionStyleDestructive
                                              handler:^(__unused UIAlertAction *action) {
        [weakSelf presentCoinAdjustmentSheetForUserId:userId email:email reversal:YES];
    }]];
    [choice addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZLedger.RenameDisplayName", nil)
                                                style:UIAlertActionStyleDefault
                                              handler:^(__unused UIAlertAction *action) {
        [weakSelf presentRenameDisplayNameForUserId:userId email:email];
    }]];
    [choice addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZLedger.Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    choice.popoverPresentationController.sourceView = self.view;
    choice.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:choice animated:YES completion:nil];
}

- (void)presentCoinAdjustmentSheetForUserId:(NSString *)userId
                                      email:(NSString *)email
                                   reversal:(BOOL)isReversal {
    NSString *displayEmail = email.length ? email : (userId.length ? userId : @"(unknown account)");
    NSString *verb = isReversal ? @"Reverse" : @"Grant";
    NSString *ledgerTerm = isReversal ? @"manual reversal" : @"manual grant";

    UIAlertController *inputAlert = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:NSLocalizedString(@"EZLedger.ManualCoins", nil), verb]
                         message:[NSString stringWithFormat:
                            @"Account: %@\n\nEnter how many coins to %@ and a short reason. "
                            @"This is logged to the ledger as a %@; prior entries remain visible.",
                            displayEmail, isReversal ? @"remove" : @"grant", ledgerTerm]
                  preferredStyle:UIAlertControllerStyleAlert];

    [inputAlert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        EZInstallKeyboardDoneBar(textField);
        textField.placeholder = isReversal ? NSLocalizedString(@"EZLedger.CoinsToRemoveEG100", nil) : NSLocalizedString(@"EZLedger.CoinsToGrantEG100", nil);
        textField.keyboardType = UIKeyboardTypeNumberPad;
    }];
    [inputAlert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        EZInstallKeyboardDoneBar(textField);
        textField.placeholder = NSLocalizedString(@"EZLedger.ReasonEGRefundForFailed", nil);
        textField.autocapitalizationType = UITextAutocapitalizationTypeSentences;
    }];

    [inputAlert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZLedger.Cancel", nil)
                                                    style:UIAlertActionStyleCancel
                                                  handler:nil]];

    __weak typeof(self) weakSelf = self;
    [inputAlert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZLedger.Next", nil)
                                                    style:UIAlertActionStyleDefault
                                                  handler:^(UIAlertAction *action) {
        NSString *amountText = inputAlert.textFields.firstObject.text;
        NSString *reason = [inputAlert.textFields.lastObject.text
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

        NSInteger amount = [amountText integerValue];
        BOOL amountLooksNumeric = amountText.length > 0 &&
            [[NSCharacterSet decimalDigitCharacterSet] isSupersetOfSet:
                [NSCharacterSet characterSetWithCharactersInString:amountText]];

        if (!amountLooksNumeric || amount <= 0) {
            [weakSelf presentSimpleAlertWithTitle:NSLocalizedString(@"EZLedger.InvalidAmount", nil)
                                          message:NSLocalizedString(@"EZLedger.EnterAWholeNumberOfCoins", nil)];
            return;
        }
        if (reason.length == 0) {
            [weakSelf presentSimpleAlertWithTitle:NSLocalizedString(@"EZLedger.ReasonRequired", nil)
                                          message:NSLocalizedString(@"EZLedger.AShortReasonIsRequiredSo", nil)];
            return;
        }

        [weakSelf presentCoinAdjustmentConfirmationForUserId:userId
                                                        email:displayEmail
                                                       amount:amount
                                                       reason:reason
                                                    reversal:isReversal];
    }]];

    [self presentViewController:inputAlert animated:YES completion:nil];
}

// Second, explicit confirmation restating the account, amount, and reason —
// the last checkpoint before crediting a real account.
- (void)presentCoinAdjustmentConfirmationForUserId:(NSString *)userId
                                               email:(NSString *)email
                                              amount:(NSInteger)amount
                                              reason:(NSString *)reason
                                           reversal:(BOOL)isReversal {
    NSString *verb = isReversal ? @"Reverse" : @"Grant";
    UIAlertController *confirm = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:NSLocalizedString(@"EZLedger.Confirm", nil), verb]
                         message:[NSString stringWithFormat:
                            @"%@ %ld coins %@:\n%@\n\nReason: %@\n\nThis creates a permanent, auditable ledger entry.",
                            verb, (long)amount, isReversal ? @"from" : @"to", email, reason]
                  preferredStyle:UIAlertControllerStyleAlert];

    [confirm addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZLedger.Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];

    __weak typeof(self) weakSelf = self;
    [confirm addAction:[UIAlertAction actionWithTitle:isReversal ? NSLocalizedString(@"EZLedger.ReverseCoins", nil) : NSLocalizedString(@"EZLedger.GrantCoins", nil)
                                                 style:UIAlertActionStyleDestructive
                                               handler:^(UIAlertAction *action) {
        [weakSelf performCoinAdjustmentForUserId:userId email:email amount:amount reason:reason reversal:isReversal];
    }]];

    [self presentViewController:confirm animated:YES completion:nil];
}

- (void)performCoinAdjustmentForUserId:(NSString *)userId
                                  email:(NSString *)email
                                 amount:(NSInteger)amount
                                 reason:(NSString *)reason
                              reversal:(BOOL)isReversal {
    if (!self.adminSecret.length) {
        [self presentSimpleAlertWithTitle:NSLocalizedString(@"EZLedger.NotAuthenticated", nil)
                                  message:NSLocalizedString(@"EZLedger.AdminSecretIsMissingPullTo", nil)];
        return;
    }
    if (![EZAuthManager shared].accessToken) {
        [self presentSimpleAlertWithTitle:NSLocalizedString(@"EZLedger.NotAuthenticated", nil) message:NSLocalizedString(@"EZLedger.NoActiveSessionWasFound", nil)];
        return;
    }

    [self.spinner startAnimating];
    __weak typeof(self) weakSelf = self;
    [[EZAuthManager shared] getValidAccessToken:^(NSString *token, NSError *tokenError) {
        if (!token.length) {
            dispatch_async(dispatch_get_main_queue(), ^{
                typeof(self) self = weakSelf;
                [self.spinner stopAnimating];
                [self presentSimpleAlertWithTitle:NSLocalizedString(@"EZLedger.NotAuthenticated", nil)
                                           message:tokenError.localizedDescription ?: NSLocalizedString(@"EZLedger.YourSessionCouldNotBeRefreshed", nil)];
            });
            return;
        }
        NSString *urlString = [NSString stringWithFormat:@"%@%@", kAdminLedgerBase, kGrantCoinsPath];
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]];
        request.HTTPMethod = @"POST";
        request.timeoutInterval = 20;
        [request setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"];
        [request setValue:self.adminSecret forHTTPHeaderField:@"x-admin-secret"];
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
            @"user_id": userId ?: @"", @"email": email ?: @"",
            @"amount": @(amount), @"reason": reason ?: @"",
            @"operation": isReversal ? @"reversal" : @"grant",
            // Allows a safe retry of this exact submission if its response is
            // lost.  The server treats the request ID as idempotent.
            @"request_id": NSUUID.UUID.UUIDString,
        } options:0 error:nil];
        [[[NSURLSession sharedSession] dataTaskWithRequest:request
            completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf.spinner stopAnimating];

            NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;
            BOOL success = !error && httpResponse.statusCode >= 200 && httpResponse.statusCode < 300;

            if (!success) {
                NSDictionary *body = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
                NSString *serverError = [body[@"error"] isKindOfClass:[NSString class]] ? body[@"error"] : nil;
                NSString *detail = serverError.length ? serverError : error.localizedDescription
                    ?: [NSString stringWithFormat:@"Server returned status %ld.", (long)httpResponse.statusCode];
                if (httpResponse.statusCode == 403) {
                    strongSelf.adminSecret = nil;
                    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kAdminSecretUDKey];
                }
                [strongSelf presentSimpleAlertWithTitle:NSLocalizedString(@"EZLedger.GrantFailed", nil) message:detail];
                return;
            }

            UINotificationFeedbackGenerator *haptic = [UINotificationFeedbackGenerator new];
            [haptic notificationOccurred:UINotificationFeedbackTypeSuccess];

            // Refresh so the new manual_grant row and updated balance show up.
            strongSelf.hasMore = YES;
            [strongSelf fetchPage:0];
        });
        }] resume];
    }];
}

- (void)presentRenameDisplayNameForUserId:(NSString *)userId email:(NSString *)email {
    NSString *displayEmail = email.length ? email : (userId.length ? userId : @"(unknown account)");
    UIAlertController *inputAlert = [UIAlertController
        alertControllerWithTitle:NSLocalizedString(@"EZLedger.RenameDisplayName", nil)
                         message:[NSString stringWithFormat:
                            @"Account: %@\n\nEnter the new lounge display name for this account. "
                            @"It replaces the current name everywhere the profile is shown.",
                            displayEmail]
                  preferredStyle:UIAlertControllerStyleAlert];

    [inputAlert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        EZInstallKeyboardDoneBar(textField);
        textField.placeholder = NSLocalizedString(@"EZLedger.NewDisplayName", nil);
        textField.autocapitalizationType = UITextAutocapitalizationTypeWords;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
    }];

    [inputAlert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZLedger.Cancel", nil)
                                                    style:UIAlertActionStyleCancel
                                                  handler:nil]];
    __weak typeof(self) weakSelf = self;
    [inputAlert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZLedger.Rename", nil)
                                                    style:UIAlertActionStyleDestructive
                                                  handler:^(__unused UIAlertAction *action) {
        NSString *newName = [inputAlert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (newName.length < 2) {
            [weakSelf presentSimpleAlertWithTitle:NSLocalizedString(@"EZLedger.NameTooShort", nil)
                                          message:NSLocalizedString(@"EZLedger.ChooseADisplayNameWithAt", nil)];
            return;
        }
        [weakSelf performRenameDisplayNameForUserId:userId email:email newName:newName];
    }]];

    [self presentViewController:inputAlert animated:YES completion:nil];
}

- (void)performRenameDisplayNameForUserId:(NSString *)userId
                                    email:(NSString *)email
                                  newName:(NSString *)newName {
    if (!self.adminSecret.length) {
        [self presentSimpleAlertWithTitle:NSLocalizedString(@"EZLedger.NotAuthenticated", nil)
                                  message:NSLocalizedString(@"EZLedger.AdminSecretIsMissingPullTo", nil)];
        return;
    }
    if (![EZAuthManager shared].accessToken) {
        [self presentSimpleAlertWithTitle:NSLocalizedString(@"EZLedger.NotAuthenticated", nil) message:NSLocalizedString(@"EZLedger.NoActiveSessionWasFound", nil)];
        return;
    }

    [self.spinner startAnimating];
    __weak typeof(self) weakSelf = self;
    [[EZAuthManager shared] getValidAccessToken:^(NSString *token, NSError *tokenError) {
        if (!token.length) {
            dispatch_async(dispatch_get_main_queue(), ^{
                typeof(self) self = weakSelf;
                [self.spinner stopAnimating];
                [self presentSimpleAlertWithTitle:NSLocalizedString(@"EZLedger.NotAuthenticated", nil)
                                           message:tokenError.localizedDescription ?: NSLocalizedString(@"EZLedger.YourSessionCouldNotBeRefreshed", nil)];
            });
            return;
        }
        NSString *urlString = [NSString stringWithFormat:@"%@%@", kAdminLedgerBase, kRenameDisplayNamePath];
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]];
        request.HTTPMethod = @"POST";
        request.timeoutInterval = 20;
        [request setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"];
        [request setValue:self.adminSecret forHTTPHeaderField:@"x-admin-secret"];
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
            @"user_id": userId ?: @"", @"email": email ?: @"",
            @"new_name": newName ?: @"",
        } options:0 error:nil];
        [[[NSURLSession sharedSession] dataTaskWithRequest:request
            completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf.spinner stopAnimating];

            NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;
            BOOL success = !error && httpResponse.statusCode >= 200 && httpResponse.statusCode < 300;
            id parsedBody = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSDictionary *body = [parsedBody isKindOfClass:[NSDictionary class]] ? parsedBody : nil;

            if (!success) {
                NSString *serverError = [body[@"error"] isKindOfClass:[NSString class]] ? body[@"error"] : nil;
                NSString *detail = serverError.length ? serverError : error.localizedDescription
                    ?: [NSString stringWithFormat:@"Server returned status %ld.", (long)httpResponse.statusCode];
                if (httpResponse.statusCode == 403) {
                    strongSelf.adminSecret = nil;
                    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kAdminSecretUDKey];
                }
                [strongSelf presentSimpleAlertWithTitle:NSLocalizedString(@"EZLedger.RenameFailed", nil) message:detail];
                return;
            }

            UINotificationFeedbackGenerator *haptic = [UINotificationFeedbackGenerator new];
            [haptic notificationOccurred:UINotificationFeedbackTypeSuccess];

            NSString *oldName = [body[@"old_name"] isKindOfClass:[NSString class]] ? body[@"old_name"] : @"";
            NSString *savedName = [body[@"new_name"] isKindOfClass:[NSString class]] ? body[@"new_name"] : newName;
            [strongSelf presentSimpleAlertWithTitle:NSLocalizedString(@"EZLedger.DisplayNameUpdated", nil)
                                            message:oldName.length
                                                ? [NSString stringWithFormat:@"Renamed %@ to %@.", oldName, savedName]
                                                : [NSString stringWithFormat:@"Display name set to %@.", savedName]];
        });
        }] resume];
    }];
}

- (void)presentSimpleAlertWithTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                     message:message
                                                              preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// ── UITableView ───────────────────────────────────────────────────────────────

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.filteredRows.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    EZAdminLedgerCell *cell = [tableView dequeueReusableCellWithIdentifier:kLedgerCellID
                                                              forIndexPath:indexPath];
    [cell configureWithRow:self.filteredRows[(NSUInteger)indexPath.row]];

    __weak typeof(self) weakSelf = self;
    cell.grantCoinsHandler = ^(NSString *userId, NSString *email) {
        [weakSelf presentGrantCoinsSheetForUserId:userId email:email];
    };
    return cell;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return [EZAdminLedgerCell rowHeightForRow:self.filteredRows[(NSUInteger)indexPath.row]];
}

- (void)tableView:(UITableView *)tableView
  willDisplayCell:(UITableViewCell *)cell
forRowAtIndexPath:(NSIndexPath *)indexPath {
    // Paginate — load the next server page when nearing the bottom of what's
    // currently displayed. With a status filter active, filteredRows can be
    // much shorter than rows, so this triggers on the last few *filtered*
    // rows rather than self.rows, so a narrow filter (e.g. "Error") still
    // pages in more data instead of silently stopping.
    if (self.hasMore && !self.loading &&
        indexPath.row >= (NSInteger)self.filteredRows.count - 5) {
        [self fetchPage:(NSInteger)self.rows.count];
    }
}

// ── Export ────────────────────────────────────────────────────────────────────
// Export button in the nav bar generates a CSV or PDF of the current filtered
// dataset. If the user has only scrolled part-way through the results, the
// export fetches all remaining pages first (up to kExportRowLimit rows) before
// generating the file. Both formats are delivered via the standard iOS share
// sheet — Files, Mail, AirDrop, etc.

// Maximum rows the export will fetch. Exceeding this shows a warning and caps.
static NSInteger const kExportRowLimit  = 2000;
// Rows per export fetch request — server caps limit at 1000.
static NSInteger const kExportPageSize  = 1000;

// Builds the active filter query string suffix used by both fetchPage: and the
// export fetch, so both always send the same filter params to the server.
// Returns an empty string when no filter is active.
- (NSString *)activeFilterQueryString {
    if (self.activeSearchQuery.length == 0) return @"";
    // Comma-separated terms: each term is its own filter value, encoded
    // separately so the commas between them survive as separators. A
    // term containing "@" is an account email: normally account_email
    // requests that one account's complete history, including signup
    // and credits with no usage-log counterpart, and the server applies
    // it together with any feature terms. With Exclude on, email terms
    // name accounts to hide instead (exclude_account_email, several
    // allowed) and the feature terms exclude as usual.
    NSCharacterSet *encodeSet = [NSCharacterSet URLQueryAllowedCharacterSet];
    NSMutableArray<NSString *> *featureTerms = [NSMutableArray array];
    NSMutableArray<NSString *> *excludedEmails = [NSMutableArray array];
    NSString *accountEmail = nil;
    for (NSString *rawTerm in [self.activeSearchQuery componentsSeparatedByString:@","]) {
        NSString *term = [rawTerm stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceCharacterSet]];
        if (term.length == 0) continue;
        NSString *encoded = [term stringByAddingPercentEncodingWithAllowedCharacters:encodeSet];
        if ([term containsString:@"@"]) {
            if (self.excludesFeature) [excludedEmails addObject:encoded];
            else accountEmail = term;
            continue;
        }
        [featureTerms addObject:encoded];
    }
    NSMutableString *query = [NSMutableString string];
    if (accountEmail.length) {
        [query appendFormat:@"&account_email=%@",
            [accountEmail stringByAddingPercentEncodingWithAllowedCharacters:encodeSet]];
    }
    if (excludedEmails.count) {
        [query appendFormat:@"&exclude_account_email=%@",
            [excludedEmails componentsJoinedByString:@","]];
    }
    if (featureTerms.count) {
        [query appendFormat:@"&%@=%@", self.excludesFeature ? @"exclude_feature" : @"feature",
            [featureTerms componentsJoinedByString:@","]];
    }
    return query;
}

- (void)exportButtonTapped {
    if (self.loading) return; // Pagination in progress — wait for it to finish

    if (!self.hasMore) {
        // All rows are already in memory — no extra fetch needed
        // Export what is on screen — filteredRows already has the
        // status filter and Exclude applied; raw rows would leak
        // excluded accounts back into the export.
        [self presentExportOptionsWithRows:[self.filteredRows copy]];
        return;
    }

    // Some pages haven't been loaded yet. Disable the button and show the
    // spinner while we fetch the complete dataset.
    self.exportButton.enabled = NO;
    [self.spinner startAnimating];

    // Snapshot the filter state: the export fetch reads it per page,
    // so toggling Exclude or typing mid-export would mix two datasets,
    // and the fetched pages still need the client-side Exclude/status
    // filters the table applies (the server query alone does not hide
    // a partial-term account or apply the status scope).
    BOOL snapshotExcludes = self.excludesFeature;
    NSString *snapshotQuery = [self.activeSearchQuery copy];
    NSString *snapshotStatus = [self.activeStatusFilter copy];
    NSString *snapshotFilterQuery = [self activeFilterQueryString];
    [self fetchAllRowsForExportWithFilterQuery:snapshotFilterQuery
                                    completion:^(NSArray *fetchedRows, BOOL wasCapped) {
        NSArray *allRows = [self clientFilteredRows:fetchedRows
                                           excludes:snapshotExcludes
                                              query:snapshotQuery
                                             status:snapshotStatus];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.spinner stopAnimating];
            self.exportButton.enabled = YES;

            if (wasCapped) {
                NSString *msg = [NSString stringWithFormat:
                    @"The dataset has more than %ld rows. "
                    @"Only the first %ld will be exported. "
                    @"Apply a tighter filter to export the full set.",
                    (long)kExportRowLimit, (long)kExportRowLimit];
                UIAlertController *alert = [UIAlertController
                    alertControllerWithTitle:NSLocalizedString(@"EZLedger.LargeDataset", nil)
                                     message:msg
                              preferredStyle:UIAlertControllerStyleAlert];
                [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZLedger.Cancel", nil)
                                                          style:UIAlertActionStyleCancel
                                                        handler:nil]];
                [alert addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:NSLocalizedString(@"EZLedger.ExportLdRows", nil), (long)kExportRowLimit]
                                                          style:UIAlertActionStyleDefault
                                                        handler:^(UIAlertAction *a) {
                    [self presentExportOptionsWithRows:allRows];
                }]];
                [self presentViewController:alert animated:YES completion:nil];
            } else {
                [self presentExportOptionsWithRows:allRows];
            }
        });
    }];
}

// Fetches all pages of the current filter into a temporary array without
// touching self.rows. Does NOT set self.loading — the export button is
// disabled instead so the two fetches don't interfere.
- (void)fetchAllRowsForExportWithFilterQuery:(NSString *)filterQuery
                                  completion:(void(^)(NSArray<NSDictionary *> *rows, BOOL wasCapped))completion {
    [self _fetchExportPage:0
              accumulated:[NSMutableArray array]
              filterQuery:filterQuery
               completion:completion];
}

- (void)_fetchExportPage:(NSInteger)offset
             accumulated:(NSMutableArray<NSDictionary *> *)accumulated
             filterQuery:(NSString *)filterQuery
              completion:(void(^)(NSArray<NSDictionary *> *rows, BOOL wasCapped))completion {

    NSString *token = [EZAuthManager shared].accessToken;
    if (!token.length) {
        completion([accumulated copy], NO);
        return;
    }

    NSString *urlString = [NSString stringWithFormat:
        @"%@%@?mode=user&limit=%ld&offset=%ld",
        kAdminLedgerBase, kAdminLedgerPath, (long)kExportPageSize, (long)offset];
    urlString = [urlString stringByAppendingString:filterQuery ?: @""];

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]];
    request.timeoutInterval = 30;
    [request setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"];
    [request setValue:self.adminSecret forHTTPHeaderField:@"x-admin-secret"];

    [[[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {

        NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;

        // 403 means the admin secret is wrong. Don't prompt from the export
        // path — the user can tap Refresh which handles 403 + re-prompt.
        if (httpResponse.statusCode == 403 || error || !data) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion([accumulated copy], NO);
            });
            return;
        }

        NSDictionary *json   = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSArray      *newRows = json[@"rows"];

        if ([newRows isKindOfClass:[NSArray class]]) {
            [accumulated addObjectsFromArray:newRows];
        }

        NSNumber *serverHasMoreValue = [json[@"has_more"] isKindOfClass:[NSNumber class]]
            ? json[@"has_more"] : nil;
        BOOL serverHasMore = serverHasMoreValue ? serverHasMoreValue.boolValue
            : ((NSInteger)newRows.count == kExportPageSize);
        BOOL hitCap        = (NSInteger)accumulated.count >= kExportRowLimit;

        if (serverHasMore && !hitCap) {
            [self _fetchExportPage:offset + kExportPageSize
                       accumulated:accumulated
                       filterQuery:filterQuery
                        completion:completion];
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion([accumulated copy], hitCap && serverHasMore);
            });
        }
    }] resume];
}

- (void)presentExportOptionsWithRows:(NSArray<NSDictionary *> *)rows {
    if (rows.count == 0) {
        UIAlertController *empty = [UIAlertController
            alertControllerWithTitle:NSLocalizedString(@"EZLedger.NothingToExport", nil)
                             message:NSLocalizedString(@"EZLedger.NoRowsMatchTheCurrentFilter", nil)
                      preferredStyle:UIAlertControllerStyleAlert];
        [empty addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:empty animated:YES completion:nil];
        return;
    }

    NSString *filterDesc = self.activeSearchQuery.length > 0
        ? [NSString stringWithFormat:@"Filter: %@  —  ", self.activeSearchQuery]
        : @"";
    NSString *subtitle = [NSString stringWithFormat:NSLocalizedString(@"EZLedger.LdRows", nil), filterDesc, (long)rows.count];

    UIAlertController *formatPicker = [UIAlertController
        alertControllerWithTitle:NSLocalizedString(@"EZLedger.ExportLedger", nil)
                         message:subtitle
                  preferredStyle:UIAlertControllerStyleActionSheet];

    [formatPicker addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZLedger.CsvSpreadsheetNumbersExcel", nil)
                  style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
            NSData   *csvData  = [self generateCSVFromRows:rows];
            NSString *fileName = [self exportFileNameWithExtension:@"csv"];
            [self presentShareSheetWithData:csvData fileName:fileName];
    }]];

    [formatPicker addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"EZLedger.PdfFormattedReport", nil)
                  style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
            NSData   *pdfData  = [self generatePDFFromRows:rows];
            NSString *fileName = [self exportFileNameWithExtension:@"pdf"];
            [self presentShareSheetWithData:pdfData fileName:fileName];
    }]];

    [formatPicker addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"EZLedger.Cancel", nil)
                                                     style:UIAlertActionStyleCancel
                                                   handler:nil]];

    // iPad requires an anchor; on iPhone this is ignored
    formatPicker.popoverPresentationController.barButtonItem = self.exportButton;
    [self presentViewController:formatPicker animated:YES completion:nil];
}

// Returns a timestamped filename that includes the active filter if set,
// with characters that are unsafe for filenames replaced by underscores.
- (NSString *)exportFileNameWithExtension:(NSString *)ext {
    NSDateFormatter *df = [NSDateFormatter new];
    df.dateFormat = @"yyyy-MM-dd_HHmm";
    NSString *dateStr = [df stringFromDate:[NSDate date]];

    if (self.activeSearchQuery.length > 0) {
        NSCharacterSet *unsafe = [[NSCharacterSet alphanumericCharacterSet] invertedSet];
        NSString *safeQuery = [[self.activeSearchQuery
            componentsSeparatedByCharactersInSet:unsafe]
            componentsJoinedByString:@"_"];
        return [NSString stringWithFormat:@"EZLedger_%@_%@.%@", safeQuery, dateStr, ext];
    }
    return [NSString stringWithFormat:@"EZLedger_all_%@.%@", dateStr, ext];
}

// ── CSV generation ────────────────────────────────────────────────────────────

- (NSData *)generateCSVFromRows:(NSArray<NSDictionary *> *)rows {
    NSMutableString *csv = [NSMutableString string];

    // Header row — matches the column order of the data rows below
    [csv appendString:
        @"Date (local time),User Email,IP Address,Feature,Model,Prompt,Coins Charged,Balance After,Input Tokens,Output Tokens,Total Tokens,API Cost USD,Cost/100 Coins,Margin %,Status,Error\n"];




    // jsonNum: safely stringifies a JSON number field, returning a fallback for
    // nil and NSNull (which JSON null deserialises to — it's truthy, so ?: misses it).
    NSString *(^jsonNum)(id, NSString *) = ^NSString *(id val, NSString *fallback) {
        return (!val || [val isKindOfClass:[NSNull class]]) ? fallback : [NSString stringWithFormat:@"%@", val];
    };

    for (NSDictionary *row in rows) {
        NSArray<NSString *> *fields = @[
            [self csvEscape:EZLedgerLocalDateString(row[@"created_at"])],
            [self csvEscape:EZLedgerMaskEmail(row[@"user_email"])],
            [self csvEscape:EZLedgerMaskIP(row[@"ip_address"])],
            [self csvEscape:row[@"feature"]],
            [self csvEscapeModel:row[@"model"] feature:row[@"feature"]],
            [self csvEscape:row[@"prompt"]],
            jsonNum(row[@"coins_charged"],      @"0"),
            jsonNum(row[@"running_balance"],    @"0"),
            jsonNum(row[@"input_tokens"],       @"0"),
            jsonNum(row[@"output_tokens"],      @"0"),
            jsonNum(row[@"total_tokens"],       @"0"),
            jsonNum(row[@"api_cost_usd"],       @"0"),
            [self csvRound:row[@"cost_per_100_coins"] decimals:4],
            [self csvRound:row[@"implied_margin_pct"] decimals:2],
            [self csvEscape:row[@"status"]],
            [self csvEscape:row[@"error_text"]],
        ];
        [csv appendString:[fields componentsJoinedByString:@","]];
        [csv appendString:@"\n"];
    }

    return [csv dataUsingEncoding:NSUTF8StringEncoding];
}

// RFC-4180 CSV escaping: wraps values containing commas, newlines, or quotes in
// double-quotes, and escapes any internal double-quotes by doubling them.
//
// Accepts any JSON-deserialised type — JSON null becomes [NSNull null] after
// deserialisation, which is a real object (truthy), not nil. Callers using
// ?: @"" don't catch it. Handling it here means every call site is safe
// regardless of what the server returns for a given field.
- (NSString *)csvEscape:(id)rawValue {
    if (!rawValue || [rawValue isKindOfClass:[NSNull class]]) return @"";
    NSString *value = [rawValue isKindOfClass:[NSString class]]
        ? (NSString *)rawValue
        : [rawValue description];
    if (!value.length) return @"";
    BOOL needsQuoting = [value containsString:@","]
                     || [value containsString:@"\n"]
                     || [value containsString:@"\""];
    if (!needsQuoting) return value;
    NSString *escapedValue = [value stringByReplacingOccurrencesOfString:@"\""
                                                            withString:@"\"\""];
    return [NSString stringWithFormat:@"\"%@\"", escapedValue];
}

// Returns a human-readable model label for CSV export.
// TTS voice IDs are opaque alphanumeric strings that mean nothing outside the
// TTS provider dashboard — they are replaced with "TTS Voice" in exports.
// All other model names (gpt-5-mini, sora-2, etc.) are kept as-is.
- (NSString *)csvEscapeModel:(id)modelValue feature:(id)featureValue {
    NSString *modelString   = [modelValue isKindOfClass:[NSString class]] ? modelValue : @"";
    NSString *featureString = [featureValue isKindOfClass:[NSString class]] ? featureValue : @"";
    BOOL looksLikeVoiceId = (modelString.length >= 16)
        && [featureString isEqualToString:@"tts"]
        && ([modelString rangeOfCharacterFromSet:
               [NSCharacterSet characterSetWithCharactersInString:@"-. "]].location == NSNotFound);
    return looksLikeVoiceId ? @"TTS Voice" : [self csvEscape:modelString];
}

// Formats a numeric JSON value to a fixed number of decimal places.
// Prevents floating-point artifacts like 78.15000000000001 from appearing in the CSV.
- (NSString *)csvRound:(id)value decimals:(NSInteger)decimals {
    if (!value || [value isKindOfClass:[NSNull class]]) return @"";
    NSString *formatString = [NSString stringWithFormat:@"%%.%ldf", (long)decimals];
    return [NSString stringWithFormat:formatString, [value doubleValue]];
}

// ── PDF generation ────────────────────────────────────────────────────────────
// Builds an HTML table and renders it to PDF via UIMarkupTextPrintFormatter.
// Landscape US Letter (792×612pt) gives enough horizontal room for the columns.

- (NSData *)generatePDFFromRows:(NSArray<NSDictionary *> *)rows {
    NSString *html = [self buildHTMLReportForRows:rows];

    UIMarkupTextPrintFormatter *formatter =
        [[UIMarkupTextPrintFormatter alloc] initWithMarkupText:html];
    UIPrintPageRenderer *renderer = [[UIPrintPageRenderer alloc] init];
    [renderer addPrintFormatter:formatter startingAtPageAtIndex:0];

    CGRect paperRect    = CGRectMake(0, 0, 792, 612);  // US Letter landscape
    CGRect printableRect = CGRectInset(paperRect, 36, 36);
    [renderer setValue:[NSValue valueWithCGRect:paperRect]     forKey:@"paperRect"];
    [renderer setValue:[NSValue valueWithCGRect:printableRect] forKey:@"printableRect"];

    NSMutableData *pdfData = [NSMutableData data];
    UIGraphicsBeginPDFContextToData(pdfData, CGRectZero, nil);
    for (NSInteger pageIndex = 0; pageIndex < renderer.numberOfPages; pageIndex++) {
        UIGraphicsBeginPDFPage();
        [renderer drawPageAtIndex:pageIndex inRect:UIGraphicsGetPDFContextBounds()];
    }
    UIGraphicsEndPDFContext();
    return pdfData;
}

- (NSString *)buildHTMLReportForRows:(NSArray<NSDictionary *> *)rows {
    NSDateFormatter *df = [NSDateFormatter new];
    df.dateStyle = NSDateFormatterMediumStyle;
    df.timeStyle = NSDateFormatterShortStyle;
    NSString *exportDate = [df stringFromDate:[NSDate date]];

    NSString *filterLine = self.activeSearchQuery.length > 0
        ? [NSString stringWithFormat:@"Filter: %@ &nbsp;|&nbsp; ",
           [self htmlEscape:self.activeSearchQuery]]
        : @"";

    NSMutableString *html = [NSMutableString string];
    [html appendString:@"<!DOCTYPE html><html><head><meta charset='UTF-8'><style>"
     @"body{font-family:-apple-system,Helvetica;font-size:8.5px;color:#111;margin:0}"
     @"h1{font-size:13px;margin:0 0 3px}"
     @".meta{font-size:7.5px;color:#555;margin-bottom:8px}"
     @"table{width:100%;border-collapse:collapse;page-break-inside:auto}"
     @"thead{display:table-header-group}"   /* repeat header on each printed page */
     @"th{background:#0d1117;color:#e6c94a;padding:4px 5px;text-align:left;font-size:7.5px;white-space:nowrap}"
     @"td{padding:3px 5px;border-bottom:1px solid #e8e8e8;font-size:7.5px;vertical-align:top}"
     @"tr:nth-child(even)td{background:#f7f7f7}"
     @".debit{color:#b71c1c;font-weight:600}"
     @".credit{color:#1b5e20;font-weight:600}"
     @".err{color:#b71c1c}"
     @"</style></head><body>"];

    [html appendFormat:@"<h1>EZCompleteAI Admin Ledger</h1>"
     @"<div class='meta'>%@Exported: %@ &nbsp;|&nbsp; %ld rows</div>",
     filterLine, exportDate, (long)rows.count];

    [html appendString:
     @"<table><thead><tr>"
     @"<th>Date (local time)</th><th>Email</th><th>Feature</th><th>Model</th><th>Prompt</th>"
     @"<th>Coins</th><th>Balance</th><th>Tokens</th><th>API Cost</th>"
     @"<th>¢/100</th><th>Status</th>"
     @"</tr></thead><tbody>"];

    for (NSDictionary *row in rows) {
        NSString *dateStr = EZLedgerLocalDateString(row[@"created_at"]);

        NSInteger coins     = [row[@"coins_charged"] integerValue];
        NSString *coinClass = coins > 0 ? @"debit" : @"credit";
        NSString *coinStr   = [NSString stringWithFormat:@"%@%ld",
                               coins > 0 ? @"−" : @"+", (long)ABS(coins)];

        NSString *statusStr = row[@"status"] ?: @"";
        NSString *statusClass = [statusStr isEqualToString:@"error"] ? @" class='err'" : @"";

        [html appendFormat:
         @"<tr>"
         @"<td>%@</td>"
         @"<td>%@</td>"
         @"<td>%@</td>"
         @"<td>%@</td>"
         @"<td class='%@'>%@</td>"
         @"<td>%@</td>"
         @"<td>%@</td>"
         @"<td>$%@</td>"
         @"<td>%@</td>"
         @"<td%@>%@</td>"
         @"</tr>",
         [self htmlEscape:dateStr],
         [self htmlEscape:EZLedgerMaskEmail(row[@"user_email"])],
         [self htmlEscape:row[@"feature"]    ?: @""],
         [self htmlEscape:row[@"model"]      ?: @""],
         coinClass, coinStr,
         row[@"running_balance"]    ?: @"",
         row[@"total_tokens"]       ?: @"",
         row[@"api_cost_usd"]       ?: @"0",
         row[@"cost_per_100_coins"] ?: @"",
         statusClass,
         [self htmlEscape:statusStr]];
    }

    [html appendString:@"</tbody></table></body></html>"];
    return html;
}

// Escapes the five characters that have special meaning in HTML.
// Accepts any JSON-deserialised type — same NSNull hazard as csvEscape:.
- (NSString *)htmlEscape:(id)rawValue {
    if (!rawValue || [rawValue isKindOfClass:[NSNull class]]) return @"";
    NSString *string = [rawValue isKindOfClass:[NSString class]]
        ? (NSString *)rawValue
        : [rawValue description];
    if (!string.length) return @"";
    return [[[[[string
        stringByReplacingOccurrencesOfString:@"&"  withString:@"&amp;"]
        stringByReplacingOccurrencesOfString:@"<"  withString:@"&lt;"]
        stringByReplacingOccurrencesOfString:@">"  withString:@"&gt;"]
        stringByReplacingOccurrencesOfString:@"\""  withString:@"&quot;"]
        stringByReplacingOccurrencesOfString:@"'"  withString:@"&#39;"];
}

// ── Share sheet ───────────────────────────────────────────────────────────────

- (void)presentShareSheetWithData:(NSData *)fileData fileName:(NSString *)fileName {
    if (!fileData.length) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:NSLocalizedString(@"EZLedger.ExportFailed", nil)
                             message:NSLocalizedString(@"EZLedger.TheFileCouldNotBeGenerated", nil)
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    NSURL *tempURL = [[NSURL fileURLWithPath:NSTemporaryDirectory()]
        URLByAppendingPathComponent:fileName];

    NSError *writeError;
    [fileData writeToURL:tempURL options:NSDataWritingAtomic error:&writeError];

    if (writeError) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:NSLocalizedString(@"EZLedger.ExportFailed", nil)
                             message:writeError.localizedDescription
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    UIActivityViewController *activityVC = [[UIActivityViewController alloc]
        initWithActivityItems:@[tempURL]
        applicationActivities:nil];
    // These activity types don't make sense for a data file
    activityVC.excludedActivityTypes = @[
        UIActivityTypeAssignToContact,
        UIActivityTypePostToFacebook,
        UIActivityTypePostToTwitter,
        UIActivityTypePostToWeibo,
    ];
    activityVC.popoverPresentationController.barButtonItem = self.exportButton;
    [self presentViewController:activityVC animated:YES completion:nil];
}

// ── UISearchBarDelegate ───────────────────────────────────────────────────────

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    [self.searchDebounceTimer invalidate];
    self.searchDebounceTimer = nil;

    NSString *trimmed = [searchText stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];

    if (trimmed.length == 0) {
        // Clear filter immediately — no debounce needed for an empty field
        self.activeSearchQuery = nil;
        if (self.excludesFeature) [self refreshFilteredRows];
        self.hasMore = YES;
        [self fetchPage:0];
        return;
    }

    // Store the pending query and wait 0.4s after the last keystroke before
    // hitting the server — avoids a request for every character typed.
    // In Exclude mode, hide matching rows already in memory right away,
    // the same as toggling Exclude does.
    self.activeSearchQuery = trimmed;
    if (self.excludesFeature) [self refreshFilteredRows];
    self.searchDebounceTimer = [NSTimer scheduledTimerWithTimeInterval:0.4
                                                                target:self
                                                              selector:@selector(searchDebounceTimerFired)
                                                              userInfo:nil
                                                               repeats:NO];
}

- (void)searchDebounceTimerFired {
    self.searchDebounceTimer = nil;
    self.hasMore = YES;
    [self fetchPage:0];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    // Keyboard Search button — fire immediately without waiting for the timer.
    // Sync the query from the field itself so the fetch always matches
    // what is on screen, even if a textDidChange was coalesced away.
    NSString *trimmed = [searchBar.text stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    self.activeSearchQuery = trimmed.length ? trimmed : nil;
    [searchBar resignFirstResponder];
    [self.searchDebounceTimer invalidate];
    self.searchDebounceTimer = nil;
    self.hasMore = YES;
    [self fetchPage:0];
}

- (void)searchBar:(UISearchBar *)searchBar selectedScopeButtonIndexDidChange:(NSInteger)selectedScope {
    switch (selectedScope) {
        case 1:  self.activeStatusFilter = @"completed"; break;
        case 2:  self.activeStatusFilter = @"pending";   break;
        case 3:  self.activeStatusFilter = @"error";     break;
        default: self.activeStatusFilter = nil;          break;
    }
    [self refreshFilteredRows];
}

// Recomputes filteredRows from rows using activeStatusFilter, reloads the
// table, and updates the subtitle/empty-state text to reflect both the
// text search and the status filter, whichever are active.
- (NSArray<NSDictionary *> *)clientFilteredRows:(NSArray<NSDictionary *> *)rows
                                       excludes:(BOOL)excludes
                                          query:(NSString *)query
                                         status:(NSString *)statusFilter {
    // Exclude is also enforced here, on whatever rows are in memory,
    // so the table can never show a row the current Exclude state
    // says to hide — even while the refetch is still in flight, and
    // even for a partial term like "djvs23" (no @, so the server
    // query treats it as a feature term and would not hide the
    // account). A row is hidden when any term matches its email or
    // its feature, case-insensitively. The export path runs the same
    // filters over its fetched pages.
    NSArray<NSDictionary *> *sourceRows = rows;
    if (excludes && query.length > 0) {
        NSMutableArray<NSString *> *terms = [NSMutableArray array];
        for (NSString *rawTerm in [query componentsSeparatedByString:@","]) {
            NSString *term = [rawTerm stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (term.length) [terms addObject:term.lowercaseString];
        }
        if (terms.count) {
            NSMutableArray<NSDictionary *> *kept = [NSMutableArray array];
            for (NSDictionary *row in rows) {
                NSString *email = [row[@"user_email"] isKindOfClass:[NSString class]]
                    ? [row[@"user_email"] lowercaseString] : @"";
                NSString *feature = [row[@"feature"] isKindOfClass:[NSString class]]
                    ? [row[@"feature"] lowercaseString] : @"";
                BOOL hidden = NO;
                for (NSString *term in terms) {
                    if ([email containsString:term] || [feature containsString:term]) {
                        hidden = YES;
                        break;
                    }
                }
                if (!hidden) [kept addObject:row];
            }
            sourceRows = kept;
        }
    }
    if (statusFilter.length == 0) {
        return [sourceRows copy];
    }
    NSMutableArray<NSDictionary *> *matched = [NSMutableArray array];
    for (NSDictionary *row in sourceRows) {
        NSString *status = [row[@"status"] isKindOfClass:[NSString class]]
            ? row[@"status"] : @"complete";
        if (!status.length) status = @"complete";
        BOOL isMatch = NO;
        if ([statusFilter isEqualToString:@"completed"]) {
            isMatch = ![status isEqualToString:@"pending"] && ![status isEqualToString:@"error"];
        } else {
            isMatch = [status isEqualToString:statusFilter];
        }
        if (isMatch) [matched addObject:row];
    }
    return [matched copy];
}

- (void)refreshFilteredRows {
    self.filteredRows = [self clientFilteredRows:self.rows
                                        excludes:self.excludesFeature
                                           query:self.activeSearchQuery
                                          status:self.activeStatusFilter];

    [self.tableView reloadData];

    NSMutableArray<NSString *> *filterParts = [NSMutableArray array];
    if (self.activeSearchQuery.length > 0) [filterParts addObject:self.excludesFeature ? [NSString stringWithFormat:@"excluding %@", self.activeSearchQuery] : self.activeSearchQuery];
    if (self.activeStatusFilter.length > 0) [filterParts addObject:self.activeStatusFilter];
    [self.summaryView setFilterDescription:filterParts.count
        ? [filterParts componentsJoinedByString:@" • "] : nil];

    self.emptyLabel.hidden = self.filteredRows.count > 0;
    if (self.filteredRows.count == 0) {
        self.emptyLabel.text = filterParts.count
            ? [NSString stringWithFormat:@"No results for \"%@\"", [filterParts componentsJoinedByString:@" • "]]
            : NSLocalizedString(@"EZLedger.NoTransactionsFound", nil);
    }
}

// ── Actions ───────────────────────────────────────────────────────────────────

- (void)refreshTapped {
    // Preserve the active filter — refresh re-runs the current query from page 0
    self.hasMore = YES;
    [self fetchPage:0];
}

- (void)excludeButtonTapped {
    self.excludesFeature = !self.excludesFeature;
    [self updateExcludeButtonAppearance];
    self.hasMore = YES;
    // Reflect the new state on the rows already in memory right away;
    // the refetch then replaces them with the server's page.
    [self refreshFilteredRows];
    [self fetchPage:0];
}

- (void)updateExcludeButtonAppearance {
    self.excludeButton.title = self.excludesFeature ? NSLocalizedString(@"EZLedger.ExcludingOn", nil) : NSLocalizedString(@"EZLedger.ExcludingOff", nil);
    self.excludeButton.tintColor = self.excludesFeature ? [UIColor systemRedColor] : EZGold();
}

- (void)closeTapped {
    [self.searchDebounceTimer invalidate];
    self.searchDebounceTimer = nil;
    // A completion landing after dismissal would retain this screen
    // and could re-present the admin-secret prompt from it.
    self.fetchGeneration++;
    [self.currentFetchTask cancel];
    self.currentFetchTask = nil;
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

#endif // DEBUG
