// EZCoinUsageViewController.m
// EZCompleteUI v6.8
//
// Purpose:
//   Shows the signed-in user's coin history (every charge and credit) as a
//   scrolling list, newest first, with the running balance at the top. Rows
//   come from the get-usage-log Edge Function; this screen only displays them
//   and never decides what anything costs. Casino-style features (slots and
//   blackjack) store a multi-line audit trail in each row's prompt field, so
//   those rows get taller cells.
//
// Changes (coin usage fix):
//   - Refunded rows now show a green "+N coins refunded" line (net 0 when the
//     refund covers the charge) and "Balance after charge", instead of a bare
//     debit next to "refunded automatically". Reads coins_refunded when the
//     server sends it; until then falls back to the error text. The summary
//     total is net of refunds.
//   - Superseded pending image placeholders (image_low/medium/high rows that
//     never resolve once the real image row lands) are dropped so each image
//     job shows once; a genuinely in-flight placeholder shows "In progress…"
//     with no debit, since nothing has been charged yet.
//   - Cell rebuilt as a vertical stack with automatic row height: date on its
//     own line, prompt/detail wrap at full size, no overlapping or squeezed
//     labels, slot/blackjack audit text fully visible.
//   - Titles come from prefix rules (image_* is always "Image Generation";
//     the model and quality live in the small detail line only), chat rows
//     show token counts instead of a per-unit breakdown, and every number is
//     comma-formatted for the current locale.
//
// Changes from v6.7:
//   - Added the "brainrot_blackjack" feature: friendly name "Blackjack" and a
//     🃏 icon. Each blackjack row shows bet, "You vs Dealer" totals and the
//     result on separate lines, so it gets a taller prompt area and cell.
//   - Folded the hardcoded Supabase URL onto EZSupabaseConfig.h (EZSupabaseURL),
//     as that header's own note recommended, so the project URL lives in one
//     place.
//
// Changes from v6.6:
//   - Added the "elevenlabs_music" feature to the friendly-name and icon maps
//     so AI music generations show as "AI Music" with a 🎵 instead of the raw
//     feature key and generic coin icon.
//
// Changes from v6.5:
//   - Fixed: balance at top always showed 0. Root cause: self.currentBalance was
//     never seeded before fetchPage — it started at 0 and updateSummary ran with
//     that value. Now seeded from [EZEntitlementManager shared].coinBalance in
//     viewDidLoad so the header shows the correct balance immediately, even before
//     the network response arrives. The edge function response still updates it
//     on arrival as before.
//   - Also calls refreshBalanceWithCompletion before fetchPage so the value is
//     fresh from the server, not just whatever was last cached in memory.
//   - Fixed: TTS rows showed "(67 × 0 ea.)" because quantity stores char count,
//     not a repeating unit — TTS now shows "−2 coins (67 chars)" instead
//
// Changes from v6.3:
//   - Fixed: quantity label was misleading — "−12 coins (2×)" implied 12 each,
//     but 12 was the total; now shows "−12 coins (2 × 6 ea.)" for clarity
//
// Changes from v6.2:
//   - Fixed: JWT (accessToken) now attached to get-usage-log request — was commented
//     out, causing edge function to return no rows for every user
//   - Fixed: idToken → accessToken to match EZAuthManager property name
//   - Fixed: network errors and JSON parse failures now surface to UI instead of
//     silently returning (was showing "No usage yet" for all failure modes)
//   - Fixed: emptyLabel text reset to "No usage yet" at start of each fresh fetch
//     so stale error messages don't persist across retries
//   - Added: raw response NSLog when JSON parse fails to aid edge function debugging

#import "EZCoinUsageViewController.h"
#import "EZTheme.h"
#import "EZAuthManager.h"
#import "EZEntitlementManager.h"
#import "EZSupabaseConfig.h"

static NSString *const kUsageCellID  = @"EZUsageCell";
static NSInteger const kPageSize     = 100;

// ── Colors & helpers ──────────────────────────────────────────────────────────

static UIColor *EZUBg(void)   { return [EZTheme backgroundColor]; }
static UIColor *EZUCard(void) { return [EZTheme cardColor]; }
static UIColor *EZUGold(void) { return [EZTheme goldColor]; }
static UIColor *EZUMuted(void){ return [[EZTheme secondaryTextColor] colorWithAlphaComponent:0.75]; }

#define EZULOC(key, fallback) \
    NSLocalizedStringWithDefaultValue(key, nil, NSBundle.mainBundle, fallback, nil)

// Comma-grouped number for display ("404,991"), current locale.
static NSString *EZUNum(NSInteger value) {
    static NSNumberFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSNumberFormatter new];
        formatter.numberStyle = NSNumberFormatterDecimalStyle;
        formatter.locale = [NSLocale currentLocale];
    });
    return [formatter stringFromNumber:@(value)]
        ?: [NSString stringWithFormat:@"%ld", (long)value];
}

static NSString *EZUHumanized(NSString *feature) {
    NSString *spaced = [[feature stringByReplacingOccurrencesOfString:@"_" withString:@" "]
        stringByReplacingOccurrencesOfString:@"-" withString:@" "];
    return [spaced capitalizedString];
}

static NSString *friendlyFeatureName(NSString *feature) {
    // Prefix rules first: image_<model>_<quality> rows must never render the
    // raw model identifier as the title (model goes in the detail line).
    if ([feature hasPrefix:@"image_"] || [feature isEqualToString:@"image"]) {
        return EZULOC(@"EZUsage.ImageGeneration", @"Image Generation");
    }
    if ([feature hasPrefix:@"chat"]) {
        return [feature containsString:@"premium"]
            ? EZULOC(@"EZUsage.AIChatPremium", @"AI Chat (Premium)")
            : EZULOC(@"EZUsage.AIChat", @"AI Chat");
    }
    NSDictionary *map = @{
        @"chat_mini":       @"AI Chat",
        @"chat_standard":   @"AI Chat",
        @"chat_premium":    @"AI Chat (Premium)",
        @"image_low":       @"Image Generation",
        @"image_medium":    @"Image Generation",
        @"image_high":      @"Image Generation (High Quality)",
        @"dalle3_standard": @"DALL·E Image",
        @"dalle3_hd":       @"DALL·E HD Image",
        @"sora_4s":         @"AI Video (4s)",
        @"sora_8s":         @"AI Video (8s)",
        @"sora_10s":        @"AI Video (10s)",
        @"sora_12s":        @"AI Video (12s)",
        @"sora_16s":        @"AI Video (16s)",
        @"sora_pro_4s":     @"AI Video Pro (4s)",
        @"sora_pro_8s":     @"AI Video Pro (8s)",
        @"sora_pro_10s":    @"AI Video Pro (10s)",
        @"sora_pro_12s":    @"AI Video Pro (12s)",
        @"sora_pro_16s":    @"AI Video Pro (16s)",
        @"tts":             @"Text to Speech",
        @"elevenlabs_music": @"AI Music",
        @"voice_clone":     @"Voice Clone",
        @"whisper_minute":  @"Voice Transcription",
        @"web_search":      @"Web Search",
        @"daily_reward":    @"Daily Free Coins",
        @"brainrot_slots":  @"Brainrot Slots",
        @"brainrot_penny_slots": @"EZCoin Penny Slots",
        @"brainrot_plunder_slots": @"Plunder Bay Slots",
        @"brainrot_diamond_slots": @"Diamond Deep Slots",
        @"brainrot_golden_mandarin_slots": @"Golden Mandarin Slots",
        @"brainrot_lucky_gat_slots": @"Lucky Gat Slots",
        @"brainrot_phoenix_pavilion_slots": @"Phoenix Pavilion Slots",
        @"brainrot_starlight_odyssey_slots": @"Starlight Odyssey Slots",
        @"brainrot_penguin_parade_slots": @"Penguin Parade Slots",
        @"brainrot_nitro_rally_slots": @"Nitro Rally Slots",
        @"brainrot_blackjack": @"Blackjack",
        @"ez_rewards": @"Rewards",
    };
    NSString *mapped = map[feature];
    if (mapped) return mapped;
    if ([feature hasPrefix:@"sora"] || [feature hasPrefix:@"video_"]) {
        return EZULOC(@"EZUsage.AIVideo", @"AI Video");
    }
    if ([feature hasPrefix:@"dubbing"]) {
        return EZULOC(@"EZUsage.Dubbing", @"Dubbing");
    }
    if ([feature hasPrefix:@"music"] || [feature hasPrefix:@"song"] ||
        [feature containsString:@"elevenlabs_music"]) {
        return EZULOC(@"EZUsage.AIMusic", @"AI Music");
    }
    if ([feature hasSuffix:@"_slots"]) {
        NSString *name = [feature substringToIndex:feature.length - @"_slots".length];
        if ([name hasPrefix:@"brainrot_"]) name = [name substringFromIndex:@"brainrot_".length];
        return [NSString stringWithFormat:@"%@ Slots", EZUHumanized(name)];
    }
    // Unknown feature: humanize, but anything that still looks like a model
    // id (a digit-dot version token) gets a generic title instead.
    NSRegularExpression *versionToken =
        [NSRegularExpression regularExpressionWithPattern:@"\\d+\\.\\d+" options:0 error:nil];
    if ([versionToken firstMatchInString:feature options:0
                                   range:NSMakeRange(0, feature.length)]) {
        return EZULOC(@"EZUsage.AIGeneration", @"AI Generation");
    }
    return EZUHumanized(feature);
}

static NSString *featureIcon(NSString *feature) {
    if ([feature hasPrefix:@"chat"])    return @"💬";
    if ([feature hasPrefix:@"image"] ||
        [feature hasPrefix:@"dalle"])   return @"🖼";
    if ([feature hasPrefix:@"sora"] || [feature hasPrefix:@"video_"]) return @"🎬";
    if ([feature hasPrefix:@"dubbing"]) return @"🎙";
    if ([feature hasPrefix:@"music"] || [feature hasPrefix:@"song"]) return @"🎵";
    if ([feature isEqual:@"tts"])       return @"🔊";
    if ([feature isEqual:@"elevenlabs_music"]) return @"🎵";
    if ([feature isEqual:@"voice_clone"]) return @"🎤";
    if ([feature isEqual:@"whisper_minute"]) return @"🎙";
    if ([feature isEqual:@"web_search"]) return @"🔍";
    if ([feature isEqual:@"daily_reward"] || [feature isEqual:@"ez_rewards"]) return @"🎁";
    if ([feature hasSuffix:@"_slots"]) return @"🎰";
    if ([feature isEqual:@"brainrot_blackjack"]) return @"🃏";
    return @"🪙";
}

// ── NSNull-safe helpers ───────────────────────────────────────────────────────

static NSString *safeString(id value) {
    if (!value || value == (id)kCFNull) return @"";
    if ([value isKindOfClass:[NSString class]]) return (NSString *)value;
    if ([value respondsToSelector:@selector(description)]) {
        return [[value description] copy];
    }
    return @"";
}

static NSNumber *safeNumber(id value) {
    if (!value || value == (id)kCFNull) return nil;
    if ([value isKindOfClass:[NSNumber class]]) return (NSNumber *)value;
    if ([value isKindOfClass:[NSString class]]) {
        NSString *strValue = (NSString *)value;
        if (strValue.length == 0) return nil;
        return @([strValue longLongValue]);
    }
    return nil;
}

// Coins refunded for a row. Prefers the server's coins_refunded; until the
// server sends it, an error row whose text says the charge was refunded is
// treated as refunded in full (that is what the server does today).
static NSInteger EZURefundedCoins(NSDictionary *row) {
    // A present coins_refunded (even 0) is the server's answer; only
    // rows from before the field existed fall back to the error text,
    // and only on wording that says the refund actually happened —
    // a bare "refund" also matches "refund failed" / "not refunded".
    NSNumber *serverRefunded = safeNumber(row[@"coins_refunded"]);
    if (serverRefunded) return MAX(serverRefunded.integerValue, 0);
    if ([safeString(row[@"status"]) isEqualToString:@"error"]) {
        NSString *errorText = safeString(row[@"error_text"]);
        if ([errorText rangeOfString:@"refunded automatically"
                             options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [errorText rangeOfString:@"coins were refunded"
                             options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [errorText rangeOfString:@"charge was refunded"
                             options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return MAX([safeNumber(row[@"coins_charged"]) integerValue], 0);
        }
    }
    return 0;
}

// Server timestamps are UTC; parse the first 19 chars as UTC so the display
// formatter can show the user's local time.
static NSDate *EZUDateFromISO(NSString *isoTimestamp) {
    if (isoTimestamp.length < 19) return nil;
    static NSDateFormatter *isoFormatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        isoFormatter = [NSDateFormatter new];
        isoFormatter.locale     = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        isoFormatter.timeZone   = [NSTimeZone timeZoneForSecondsFromGMT:0];
        isoFormatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss";
    });
    return [isoFormatter dateFromString:[isoTimestamp substringToIndex:19]];
}

// Every image job first writes a pending image_low/medium/high placeholder,
// then the real image_<model>_<quality> row seconds later; the placeholder
// never resolves and was never charged. Drop a placeholder once its real row
// exists (same prompt and coins, within 3 minutes) so each job shows once.
// A placeholder with no successor is genuinely in flight and stays.
static NSArray<NSDictionary *> *EZUDedupedRows(NSArray<NSDictionary *> *rows) {
    NSMutableArray<NSDictionary *> *kept = [NSMutableArray array];
    NSMutableSet<NSDictionary *> *matchedRealRows = [NSMutableSet set];
    NSMutableSet<NSString *> *seenRequestIDs = [NSMutableSet set];
    NSMutableSet<NSString *> *seenRowIDs = [NSMutableSet set];
    for (NSDictionary *row in rows) {
        // One row per request: exact id / client_request_id duplicates
        // (overlapping pages, reserve replays) collapse to the first,
        // newest copy.
        NSString *rowID = safeString(row[@"id"]);
        if (rowID.length && [seenRowIDs containsObject:rowID]) continue;
        if (rowID.length) [seenRowIDs addObject:rowID];
        NSString *requestID = safeString(row[@"client_request_id"]);
        BOOL terminal = ![safeString(row[@"status"]) isEqualToString:@"pending"];
        if (requestID.length && terminal) {
            // Key on the row's identity, not the request alone: one
            // request can legitimately write two terminal rows
            // (debit + refund credit, reserve + settle), and dropping
            // the second hides it from the list and the summary.
            NSString *dedupeKey = [NSString stringWithFormat:@"%@|%@|%@|%ld|%ld",
                requestID, safeString(row[@"feature"]),
                safeString(row[@"status"]),
                (long)[safeNumber(row[@"coins_charged"]) integerValue],
                (long)[safeNumber(row[@"coins_refunded"]) integerValue]];
            if ([seenRequestIDs containsObject:dedupeKey]) continue;
            [seenRequestIDs addObject:dedupeKey];
        }
        NSString *feature = safeString(row[@"feature"]);
        BOOL placeholder = [safeString(row[@"status"]) isEqualToString:@"pending"] &&
            ([feature isEqualToString:@"image_low"] ||
             [feature isEqualToString:@"image_medium"] ||
             [feature isEqualToString:@"image_high"]);
        if (placeholder) {
            NSDate *placeholderDate = EZUDateFromISO(safeString(row[@"created_at"]));
            // Stale in-progress sweep: a placeholder older than 10 minutes
            // is not in flight (the server sweeper settles/refunds by
            // then); showing "In progress…" forever is the bug.
            if (placeholderDate &&
                [[NSDate date] timeIntervalSinceDate:placeholderDate] > 600) continue;
            NSString *placeholderPrompt = [safeString(row[@"prompt"])
                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            BOOL superseded = NO;
            for (NSDictionary *other in rows) {
                if (other == row || [matchedRealRows containsObject:other]) continue;
                if ([safeString(other[@"status"]) isEqualToString:@"pending"]) continue;
                if (![safeString(other[@"feature"]) hasPrefix:@"image_"]) continue;
                if ([safeNumber(other[@"coins_charged"]) integerValue] !=
                    [safeNumber(row[@"coins_charged"]) integerValue]) continue;
                // The placeholder prompt is truncated to its first
                // sentence; the real row carries the full prompt, so
                // exact equality missed every multi-sentence prompt.
                NSString *otherPrompt = safeString(other[@"prompt"]);
                if (![otherPrompt isEqualToString:placeholderPrompt] &&
                    !(placeholderPrompt.length && [otherPrompt hasPrefix:placeholderPrompt])) continue;
                NSDate *otherDate = EZUDateFromISO(safeString(other[@"created_at"]));
                if (placeholderDate && otherDate &&
                    [otherDate timeIntervalSinceDate:placeholderDate] >= -60 &&
                    [otherDate timeIntervalSinceDate:placeholderDate] <= 600) {
                    superseded = YES;
                    [matchedRealRows addObject:other];
                    break;
                }
            }
            if (superseded) continue;
        }
        [kept addObject:row];
    }
    return kept;
}

// ── Usage cell ────────────────────────────────────────────────────────────────

@interface EZUsageCell : UITableViewCell
- (void)configureWithRow:(NSDictionary *)row;
@end

@implementation EZUsageCell {
    UILabel *_iconLabel;
    UILabel *_featureLabel;
    UILabel *_timeLabel;
    UILabel *_promptLabel;
    UILabel *_coinsLabel;
    UILabel *_refundLabel;
    UILabel *_detailLabel;
    UILabel *_balanceLabel;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style
              reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];
    self.selectionStyle  = UITableViewCellSelectionStyleNone;

    UIView *card = [UIView new];
    card.backgroundColor    = EZUCard();
    card.layer.cornerRadius = 12;
    card.layer.borderWidth  = 0.5;
    card.layer.borderColor  = [UIColor colorWithWhite:1 alpha:0.07].CGColor;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:card];
    [NSLayoutConstraint activateConstraints:@[
        [card.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:5],
        [card.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-5],
        [card.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:12],
        [card.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-12],
    ]];

    // Labels wrap to a second line at full size; nothing is squeezed to fit.
    UILabel * (^lbl)(CGFloat, UIFontWeight, UIColor *) =
    ^UILabel *(CGFloat size, UIFontWeight weight, UIColor *color) {
        UILabel *label = [UILabel new];
        label.font          = [UIFont systemFontOfSize:size weight:weight];
        label.textColor     = color;
        label.numberOfLines = 0;
        label.lineBreakMode = NSLineBreakByWordWrapping;
        return label;
    };

    _iconLabel    = lbl(22, UIFontWeightRegular, [UIColor whiteColor]);
    _iconLabel.numberOfLines = 1;
    _iconLabel.textAlignment = NSTextAlignmentCenter;
    [_iconLabel.widthAnchor constraintEqualToConstant:28].active = YES;
    _featureLabel = lbl(14, UIFontWeightSemibold, [UIColor whiteColor]);
    _timeLabel    = lbl(11, UIFontWeightRegular, EZUMuted());
    _promptLabel  = lbl(12, UIFontWeightRegular, [UIColor colorWithWhite:0.70 alpha:1]);
    _coinsLabel   = lbl(15, UIFontWeightBold,    [UIColor systemOrangeColor]);
    _refundLabel  = lbl(13, UIFontWeightSemibold, [UIColor systemGreenColor]);
    _detailLabel  = lbl(11, UIFontWeightRegular, [UIColor colorWithWhite:0.55 alpha:1]);
    _balanceLabel = lbl(11, UIFontWeightRegular, EZUMuted());

    UIStackView *titleRow = [[UIStackView alloc]
        initWithArrangedSubviews:@[_iconLabel, _featureLabel]];
    titleRow.axis      = UILayoutConstraintAxisHorizontal;
    titleRow.spacing   = 8;
    titleRow.alignment = UIStackViewAlignmentTop;

    // One vertical stack, date on its own line: rows size to their content
    // (automatic dimension), so nothing overlaps or clips, including the
    // multi-line slot/blackjack audit text in the prompt.
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        titleRow, _timeLabel, _promptLabel, _coinsLabel,
        _refundLabel, _detailLabel, _balanceLabel,
    ]];
    stack.axis    = UILayoutConstraintAxisVertical;
    stack.spacing = 4;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:card.topAnchor constant:12],
        [stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-12],
        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-12],
    ]];

    return self;
}

- (void)configureWithRow:(NSDictionary *)row {
    NSString *feature  = safeString(row[@"feature"]);
    NSString *status   = safeString(row[@"status"]);
    BOOL isCredit      = [safeString(row[@"direction"]) isEqualToString:@"credit"];
    BOOL isPending     = [status isEqualToString:@"pending"] && !isCredit;
    BOOL isPennySlots  = [feature isEqualToString:@"brainrot_penny_slots"];
    NSInteger coins    = [safeNumber(row[@"coins_charged"]) integerValue];
    NSInteger balance  = [safeNumber(row[@"running_balance"]) integerValue];
    NSInteger qty      = [safeNumber(row[@"quantity"]) integerValue];
    NSInteger refunded = EZURefundedCoins(row);

    _iconLabel.text    = featureIcon(feature);
    _featureLabel.text = friendlyFeatureName(feature);

    NSString *prompt   = safeString(row[@"prompt"]);
    _promptLabel.text  = prompt;
    _promptLabel.hidden = (prompt.length == 0);

    // TTS stores character count, Whisper audio seconds and chat token count
    // in quantity, not repeating billable units — show the real unit instead
    // of a per-unit breakdown. The generic breakdown only applies when the
    // coins divide evenly into at least 1 coin per unit.
    if (isPennySlots && !isCredit && !isPending && coins == 0) {
        _coinsLabel.text = NSLocalizedString(@"EZUsage.FreeSpinNoStake", nil);
        _coinsLabel.textColor = EZUGold();
    } else if (isPending) {
        // Nothing has been charged yet; showing a debit would be wrong.
        _coinsLabel.text = EZULOC(@"EZUsage.InProgress", @"In progress…");
        _coinsLabel.textColor = EZUGold();
    } else if (isCredit) {
        _coinsLabel.text = [NSString stringWithFormat:
            EZULOC(@"EZUsage.CoinsCredit", @"+%@ coins"), EZUNum(ABS(coins))];
        _coinsLabel.textColor = [UIColor systemGreenColor];
    } else if ([feature isEqualToString:@"tts"] && qty > 0) {
        _coinsLabel.text = [NSString stringWithFormat:
            EZULOC(@"EZUsage.CoinsChars", @"−%@ coins  (%@ chars)"),
            EZUNum(coins), EZUNum(qty)];
        _coinsLabel.textColor = [UIColor systemOrangeColor];
    } else if ([feature isEqualToString:@"whisper_minute"] && qty > 0) {
        _coinsLabel.text = [NSString stringWithFormat:
            EZULOC(@"EZUsage.CoinsSeconds", @"−%@ coins  (%@ sec)"),
            EZUNum(coins), EZUNum(qty)];
        _coinsLabel.textColor = [UIColor systemOrangeColor];
    } else if ([feature hasPrefix:@"chat"] &&
               ([safeNumber(row[@"total_tokens"]) integerValue] > 0 || qty > 0)) {
        NSInteger tokens = [safeNumber(row[@"total_tokens"]) integerValue];
        if (tokens <= 0) tokens = qty;
        _coinsLabel.text = [NSString stringWithFormat:
            EZULOC(@"EZUsage.CoinsTokens", @"−%@ coins (%@ tokens)"),
            EZUNum(coins), EZUNum(tokens)];
        _coinsLabel.textColor = [UIColor systemOrangeColor];
    } else if (qty > 1 && coins % qty == 0 && coins / qty >= 1) {
        _coinsLabel.text = [NSString stringWithFormat:
            EZULOC(@"EZUsage.CoinsPerUnit", @"−%@ coins  (%@ × %@ ea.)"),
            EZUNum(coins), EZUNum(qty), EZUNum(coins / qty)];
        _coinsLabel.textColor = [UIColor systemOrangeColor];
    } else {
        _coinsLabel.text = [NSString stringWithFormat:
            EZULOC(@"EZUsage.CoinsDebit", @"−%@ coins"), EZUNum(coins)];
        _coinsLabel.textColor = [UIColor systemOrangeColor];
    }

    // Refund line: the refund lands after the charge, so the running balance
    // on this row is the balance right after charging — label it that way
    // instead of implying it already includes the refund.
    if (refunded > 0 && !isCredit && !isPending) {
        _refundLabel.hidden = NO;
        _refundLabel.text = refunded >= coins
            ? [NSString stringWithFormat:
                EZULOC(@"EZUsage.RefundedNetZero", @"+%@ coins refunded — net 0"),
                EZUNum(refunded)]
            : [NSString stringWithFormat:
                EZULOC(@"EZUsage.RefundedPartial", @"+%@ coins refunded"),
                EZUNum(refunded)];
    } else {
        _refundLabel.hidden = YES;
        _refundLabel.text = @"";
    }

    _balanceLabel.hidden = isPending;
    if (!isPending) {
        _balanceLabel.text = refunded > 0 && !isCredit
            ? [NSString stringWithFormat:
                EZULOC(@"EZUsage.BalanceAfterCharge", @"Balance after charge: %@ coins"),
                EZUNum(balance)]
            : [NSString stringWithFormat:
                EZULOC(@"EZUsage.Balance", @"Balance: %@ coins"), EZUNum(balance)];
    }

    // Detail line — quality, model, images, tokens, error. The model name
    // only ever appears here, never as the title.
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (isPending) {
        [parts addObject:EZULOC(@"EZUsage.NotChargedYet", @"Not charged yet")];
    }
    if ([feature hasPrefix:@"image_"]) {
        if ([feature hasSuffix:@"_low"]) {
            [parts addObject:EZULOC(@"EZUsage.QualityLow", @"Low quality")];
        } else if ([feature hasSuffix:@"_medium"]) {
            [parts addObject:EZULOC(@"EZUsage.QualityMedium", @"Medium quality")];
        } else if ([feature hasSuffix:@"_high"]) {
            [parts addObject:EZULOC(@"EZUsage.QualityHigh", @"High quality")];
        }
    }
    NSString *model = safeString(row[@"model"]);
    if (model.length == 0 && [feature hasPrefix:@"image_"] &&
        ![feature isEqualToString:@"image_low"] &&
        ![feature isEqualToString:@"image_medium"] &&
        ![feature isEqualToString:@"image_high"]) {
        model = [feature substringFromIndex:@"image_".length];
        for (NSString *suffix in @[@"_low", @"_medium", @"_high"]) {
            if ([model hasSuffix:suffix]) {
                model = [model substringToIndex:model.length - suffix.length];
                break;
            }
        }
    }
    if (model.length) [parts addObject:model];

    NSInteger imgCount = [safeNumber(row[@"images_returned"]) integerValue];
    if (imgCount > 0) {
        [parts addObject:[NSString stringWithFormat:@"%@ image%@",
            EZUNum(imgCount), imgCount == 1 ? @"" : @"s"]];
    }
    NSInteger tokenCount = [safeNumber(row[@"total_tokens"]) integerValue];
    if (tokenCount > 0 && ![feature hasPrefix:@"chat"]) {
        [parts addObject:[NSString stringWithFormat:@"%@ tokens", EZUNum(tokenCount)]];
    }

    if ([status isEqualToString:@"error"]) {
        NSString *errorText = safeString(row[@"error_text"]);
        NSString *warning = [NSString stringWithFormat:@"⚠️ %@",
            errorText.length ? errorText
                             : NSLocalizedString(@"EZUsage.RequestFailed", nil)];
        _detailLabel.text = parts.count
            ? [NSString stringWithFormat:@"%@\n%@",
                warning, [parts componentsJoinedByString:@"  ·  "]]
            : warning;
        _detailLabel.textColor = [UIColor systemOrangeColor];
    } else {
        _detailLabel.text = [parts componentsJoinedByString:@"  ·  "];
        _detailLabel.textColor = [UIColor colorWithWhite:0.55 alpha:1];
    }
    _detailLabel.hidden = (_detailLabel.text.length == 0);

    // Timestamp, local time, on its own line under the title.
    NSDate *parsedDate = EZUDateFromISO(safeString(row[@"created_at"]));
    if (parsedDate) {
        static NSDateFormatter *displayFormatter;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            displayFormatter = [NSDateFormatter new];
            displayFormatter.locale     = [NSLocale currentLocale];
            displayFormatter.timeZone   = [NSTimeZone localTimeZone];
            displayFormatter.dateFormat = @"MMM d, h:mm a";
        });
        _timeLabel.text = [displayFormatter stringFromDate:parsedDate];
    } else {
        _timeLabel.text = @"";
    }
    _timeLabel.hidden = (_timeLabel.text.length == 0);
}

@end

// ── Summary header ────────────────────────────────────────────────────────────

@interface EZUsageSummaryView : UIView
- (void)configureWithBalance:(NSInteger)balance
                  totalCoins:(NSInteger)totalCoins
                  totalCalls:(NSInteger)totalCalls;
+ (CGFloat)height;
@end

@implementation EZUsageSummaryView {
    UILabel *_balanceLabel;
    UILabel *_usedLabel;
    UILabel *_callsLabel;
    UILabel *_hintLabel;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    self.backgroundColor = EZUBg();

    UILabel * (^lbl)(CGFloat, UIFontWeight, UIColor *, NSTextAlignment, NSInteger) =
    ^UILabel *(CGFloat size, UIFontWeight weight, UIColor *color, NSTextAlignment alignment, NSInteger lines) {
        UILabel *label = [UILabel new];
        label.font          = [UIFont systemFontOfSize:size weight:weight];
        label.textColor     = color;
        label.textAlignment = alignment;
        label.numberOfLines = (int)lines;
        [self addSubview:label];
        return label;
    };

    _balanceLabel = lbl(30, UIFontWeightBold,    EZUGold(), NSTextAlignmentCenter, 1);
    _usedLabel    = lbl(13, UIFontWeightMedium,  [UIColor colorWithWhite:0.7 alpha:1],
                        NSTextAlignmentCenter, 1);
    _callsLabel   = lbl(12, UIFontWeightRegular, EZUMuted(), NSTextAlignmentCenter, 1);
    _hintLabel    = lbl(11, UIFontWeightRegular, EZUMuted(), NSTextAlignmentCenter, 2);
    _hintLabel.text = NSLocalizedString(@"EZUsage.ThisLogShowsCoinDeductionsAnd", nil);

    UIView *dividerLine = [UIView new];
    dividerLine.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
    dividerLine.tag = 99;
    [self addSubview:dividerLine];

    return self;
}

- (void)configureWithBalance:(NSInteger)balance
                  totalCoins:(NSInteger)totalCoins
                  totalCalls:(NSInteger)totalCalls {
    _balanceLabel.text = [NSString stringWithFormat:
        EZULOC(@"EZUsage.CoinsHeader", @"🪙 %@ coins"), EZUNum(balance)];
    _usedLabel.text    = [NSString stringWithFormat:
        EZULOC(@"EZUsage.CoinsUsedAcross", @"%@ coins used across %@ requests"),
        EZUNum(totalCoins), EZUNum(totalCalls)];
    _callsLabel.text   = @"";
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat viewWidth = self.bounds.size.width;
    CGFloat padding   = 16;
    _balanceLabel.frame = CGRectMake(0, 16, viewWidth, 40);
    _usedLabel.frame    = CGRectMake(padding, 58, viewWidth - padding * 2, 20);
    _callsLabel.frame   = CGRectMake(padding, 80, viewWidth - padding * 2, 18);
    UIView *dividerLine = [self viewWithTag:99];
    dividerLine.frame   = CGRectMake(padding * 2, 104, viewWidth - padding * 4, 0.5);
    _hintLabel.frame    = CGRectMake(padding, 110, viewWidth - padding * 2, 32);
}

+ (CGFloat)height { return 150; }

@end

// ── Main VC ───────────────────────────────────────────────────────────────────

@interface EZCoinUsageViewController () <UITableViewDelegate, UITableViewDataSource>
@property (nonatomic, strong) UITableView            *tableView;
@property (nonatomic, strong) EZUsageSummaryView     *summaryView;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *rows;
@property (nonatomic, assign) NSInteger               currentBalance;
@property (nonatomic, assign) BOOL                    loading;
@property (nonatomic, assign) BOOL                    hasMore;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UILabel                *emptyLabel;
@property (nonatomic, assign) NSInteger               nextPage;
@end

@implementation EZCoinUsageViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = EZUBg();
    self.rows     = [NSMutableArray array];
    self.hasMore  = YES;
    self.nextPage = 0;

    [self styleNav];
    [self setupTable];

    // Seed balance from the in-memory cached value immediately so the header
    // never shows 0 while the network is in flight.
    self.currentBalance = [EZEntitlementManager shared].coinBalance.integerValue;
    [self updateSummary];

    // Refresh balance from server, then kick off the usage log fetch.
    // This ensures we show a fresh coin count even if the cache is stale.
    [[EZEntitlementManager shared] refreshBalanceWithCompletion:^(NSInteger freshBalance) {
        self.currentBalance = freshBalance;
        [self updateSummary];
        [self fetchPage:0];
    }];
}

- (void)styleNav {
    self.title = NSLocalizedString(@"EZUsage.CoinUsage", nil);

    UINavigationBarAppearance *appearance = [UINavigationBarAppearance new];
    [appearance configureWithOpaqueBackground];
    appearance.backgroundColor        = EZUBg();
    appearance.titleTextAttributes    = @{NSForegroundColorAttributeName: UIColor.whiteColor};
    self.navigationItem.standardAppearance   = appearance;
    self.navigationItem.scrollEdgeAppearance = appearance;
    self.navigationController.navigationBar.tintColor = EZUGold();
}

- (void)setupTable {
    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStylePlain];
    self.tableView.delegate   = self;
    self.tableView.dataSource = self;
    self.tableView.backgroundColor           = EZUBg();
    self.tableView.separatorStyle            = UITableViewCellSeparatorStyleNone;
    self.tableView.rowHeight                 = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight        = 140;
    self.tableView.alwaysBounceVertical      = YES;
    self.tableView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentAutomatic;
    [self.tableView registerClass:EZUsageCell.class forCellReuseIdentifier:kUsageCellID];
    self.tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.tableView];

    self.summaryView = [EZUsageSummaryView new];
    self.summaryView.frame = CGRectMake(0, 0, self.view.bounds.size.width, [EZUsageSummaryView height]);
    self.tableView.tableHeaderView = self.summaryView;

    self.spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.color = [UIColor colorWithWhite:1 alpha:0.7];
    self.spinner.hidesWhenStopped = YES;
    UIView *footerView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 60)];
    self.spinner.center = CGPointMake(footerView.bounds.size.width / 2.0,
                                      footerView.bounds.size.height / 2.0);
    self.spinner.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
    [footerView addSubview:self.spinner];
    self.tableView.tableFooterView = footerView;

    self.emptyLabel = [UILabel new];
    self.emptyLabel.text          = NSLocalizedString(@"EZUsage.NoUsageYet", nil);
    self.emptyLabel.textColor     = [UIColor colorWithWhite:0.7 alpha:1];
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.hidden        = YES;
    self.emptyLabel.frame = CGRectMake(20, self.view.bounds.size.height / 3.0,
                                       self.view.bounds.size.width - 40, 60);
    self.emptyLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                       UIViewAutoresizingFlexibleTopMargin |
                                       UIViewAutoresizingFlexibleBottomMargin;
    [self.view addSubview:self.emptyLabel];
}

- (void)updateSummary {
    NSInteger totalCoins = 0;
    NSInteger debitCalls = 0;
    for (NSDictionary *row in self.rows) {
        if ([safeString(row[@"direction"]) isEqualToString:@"credit"]) continue;
        // In-flight rows have not been charged yet.
        if ([safeString(row[@"status"]) isEqualToString:@"pending"]) continue;
        // Net of refunds, so "coins used" matches what actually left.
        NSInteger net = [safeNumber(row[@"coins_charged"]) integerValue]
                      - EZURefundedCoins(row);
        totalCoins += MAX(net, 0);
        debitCalls++;
    }
    [self.summaryView configureWithBalance:self.currentBalance
                                totalCoins:totalCoins
                                totalCalls:debitCalls];
}

- (void)fetchPage:(NSInteger)page {
    if (self.loading || !self.hasMore) return;
    self.loading = YES;
    [self.spinner startAnimating];

    // Reset stale error text on fresh fetches so it doesn't persist across retries
    if (page == 0) {
        self.emptyLabel.text   = NSLocalizedString(@"EZUsage.NoUsageYet", nil);
        self.emptyLabel.hidden = YES;
    }

    // Verify the user is logged in before hitting the network
    NSString *accessToken = [EZAuthManager shared].accessToken;
    if (!accessToken.length) {
        self.loading = NO;
        [self.spinner stopAnimating];
        self.emptyLabel.text   = NSLocalizedString(@"EZUsage.PleaseSignInToViewUsage", nil);
        self.emptyLabel.hidden = NO;
        return;
    }

    NSURLComponents *urlComponents = [NSURLComponents componentsWithString:
        [EZSupabaseURL stringByAppendingString:@"/functions/v1/get-usage-log"]];
    urlComponents.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"page"  value:[NSString stringWithFormat:@"%ld", (long)page]],
        [NSURLQueryItem queryItemWithName:@"limit" value:[NSString stringWithFormat:@"%ld", (long)kPageSize]]
    ];
    NSURL *requestURL = urlComponents.URL ?:
        [NSURL URLWithString:[EZSupabaseURL stringByAppendingString:@"/functions/v1/get-usage-log"]];

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:requestURL];
    req.HTTPMethod      = @"GET";
    req.timeoutInterval = 15;
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [req setValue:[NSString stringWithFormat:@"Bearer %@", accessToken]
       forHTTPHeaderField:@"Authorization"];

    [[[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {

        if (error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.loading = NO;
                [self.spinner stopAnimating];
                if (self.rows.count == 0) {
                    self.emptyLabel.text = [NSString stringWithFormat:
                        @"Couldn't load usage\n%@", error.localizedDescription];
                    self.emptyLabel.hidden = NO;
                }
            });
            return;
        }

        NSError *jsonError = nil;
        id json = [NSJSONSerialization JSONObjectWithData:data ?: [NSData data]
                                                  options:0
                                                    error:&jsonError];
        if (jsonError || !json) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.loading = NO;
                [self.spinner stopAnimating];
                NSString *rawResponse = [[NSString alloc] initWithData:data
                                                              encoding:NSUTF8StringEncoding];
                NSLog(@"[EZCoinUsage] Non-JSON response from get-usage-log: %@", rawResponse);
                if (self.rows.count == 0) {
                    self.emptyLabel.text   = NSLocalizedString(@"EZUsage.CouldnTLoadUsageNunexpectedServer", nil);
                    self.emptyLabel.hidden = NO;
                }
            });
            return;
        }

        NSMutableArray<NSDictionary *> *newRows = [NSMutableArray array];
        BOOL hasMorePages  = NO;
        NSInteger balance  = self.currentBalance;

        if ([json isKindOfClass:[NSDictionary class]]) {
            NSDictionary *responseDict = (NSDictionary *)json;
            id rowsValue = responseDict[@"rows"];
            if ([rowsValue isKindOfClass:[NSArray class]]) {
                for (id item in (NSArray *)rowsValue) {
                    if ([item isKindOfClass:[NSDictionary class]]) {
                        [newRows addObject:item];
                    }
                }
            }
            NSNumber *balanceNumber = safeNumber(responseDict[@"balance"]);
            if (balanceNumber) balance = [balanceNumber integerValue];
            id hasMoreValue = responseDict[@"has_more"];
            if ([hasMoreValue isKindOfClass:[NSNumber class]]) {
                hasMorePages = [hasMoreValue boolValue];
            }
        } else if ([json isKindOfClass:[NSArray class]]) {
            // Flat array fallback — edge function returned rows directly
            for (id item in (NSArray *)json) {
                if ([item isKindOfClass:[NSDictionary class]]) {
                    [newRows addObject:item];
                }
            }
            NSDictionary *lastRow = newRows.lastObject;
            if (lastRow) {
                NSNumber *balanceNumber = safeNumber(lastRow[@"running_balance"]);
                if (balanceNumber) balance = [balanceNumber integerValue];
            }
            hasMorePages = (newRows.count == kPageSize);
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            self.loading = NO;
            [self.spinner stopAnimating];

            if (page == 0) {
                [self.rows removeAllObjects];
            }

            if (newRows.count > 0) {
                [self.rows addObjectsFromArray:newRows];
                self.rows = [EZUDedupedRows(self.rows) mutableCopy];
                self.nextPage          = page + 1;
                self.emptyLabel.hidden = YES;
            } else if (self.rows.count == 0) {
                self.emptyLabel.text   = NSLocalizedString(@"EZUsage.NoUsageYet", nil);
                self.emptyLabel.hidden = NO;
            }

            self.currentBalance = balance;
            self.hasMore        = hasMorePages;

            [self updateSummary];
            [self.tableView reloadData];
        });
    }] resume];
}

#pragma mark - UITableView

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.rows.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    EZUsageCell *cell = [tableView dequeueReusableCellWithIdentifier:kUsageCellID
                                                        forIndexPath:indexPath];
    [cell configureWithRow:self.rows[indexPath.row]];
    return cell;
}

- (void)tableView:(UITableView *)tableView
  willDisplayCell:(UITableViewCell *)cell
forRowAtIndexPath:(NSIndexPath *)indexPath {
    // Infinite scroll — start fetching the next page 5 rows before the end
    NSInteger triggerIndex = MAX(0, (NSInteger)self.rows.count - 5);
    if (indexPath.row >= triggerIndex && self.hasMore && !self.loading) {
        [self fetchPage:self.nextPage];
    }
}

@end