// EZSupabaseConfig.m
// EZCompleteUI

#import "EZSupabaseConfig.h"
#import "EZAuthManager.h"

NSString *const EZSupabaseURL     = @"https://spuoimtqofhbdzosrbng.supabase.co";
NSString *const EZSupabaseAnonKey = @"sb_publishable_AzEVhLuIj1nSMwZvIgKw7A__Y3Ghdtl";

#pragma mark - Store sales

static NSString *const kEZStoreSaleCacheKey = @"EZActiveStoreSaleCache";

static NSDate *EZStoreSaleDate(NSString *string) {
    if (![string isKindOfClass:[NSString class]] || string.length == 0) return nil;
    static NSISO8601DateFormatter *withFractional;
    static NSISO8601DateFormatter *plain;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        withFractional = [NSISO8601DateFormatter new];
        withFractional.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
        plain = [NSISO8601DateFormatter new];
        plain.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    });
    return [withFractional dateFromString:string] ?: [plain dateFromString:string];
}

/// Returns a plist-safe copy of a parsed JSON value: dictionaries and
/// arrays are rebuilt with every NSNull dropped. JSON null is not a
/// valid NSUserDefaults value — a store_sales row with a NULL field
/// (a multiplier-only sale has no annual_prices, so the column is NULL)
/// put NSNull into the cached sale dictionary and
/// -[NSUserDefaults setObject:forKey:] threw on every launch while
/// the sale was live. Sanitizing at parse time keeps the cache write
/// and every reader of the sale safe from any future null field.
static id EZStoreSaleSanitized(id value) {
    if ([value isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *clean = [NSMutableDictionary dictionaryWithCapacity:[value count]];
        for (id key in (NSDictionary *)value) {
            id sanitized = EZStoreSaleSanitized(value[key]);
            if (sanitized) clean[key] = sanitized;
        }
        return clean;
    }
    if ([value isKindOfClass:[NSArray class]]) {
        NSMutableArray *clean = [NSMutableArray arrayWithCapacity:[value count]];
        for (id element in (NSArray *)value) {
            id sanitized = EZStoreSaleSanitized(element);
            if (sanitized) [clean addObject:sanitized];
        }
        return clean;
    }
    if ([value isKindOfClass:[NSNull class]]) return nil;
    return value;
}

static BOOL EZStoreSaleIsLive(NSDictionary *sale, NSDate *now) {
    if (![sale isKindOfClass:[NSDictionary class]]) return NO;
    NSDate *starts = EZStoreSaleDate(sale[@"starts_at"]);
    NSDate *ends = EZStoreSaleDate(sale[@"ends_at"]);
    if (!starts || !ends) return NO;
    return [starts compare:now] != NSOrderedDescending && [ends compare:now] == NSOrderedDescending;
}

NSDictionary *EZCachedActiveStoreSale(void) {
    NSDictionary *cached = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kEZStoreSaleCacheKey];
    return EZStoreSaleIsLive(cached, [NSDate date]) ? cached : nil;
}

void EZFetchActiveStoreSale(void (^completion)(NSDictionary *sale)) {
    NSString *urlString = [NSString stringWithFormat:
        @"%@/rest/v1/store_sales?select=id,title,body,multiplier,starts_at,ends_at,annual_prices&active=eq.true&order=starts_at.desc&limit=5",
        EZSupabaseURL];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]];
    request.timeoutInterval = 10;
    [request setValue:EZSupabaseAnonKey forHTTPHeaderField:@"apikey"];
    [request setValue:[@"Bearer " stringByAppendingString:EZSupabaseAnonKey] forHTTPHeaderField:@"Authorization"];
    [[[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSDictionary *liveSale = nil;
        BOOL fetchAnswered = NO;
        if (data && !error) {
            id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([parsed isKindOfClass:[NSArray class]]) {
                fetchAnswered = YES;
                NSDate *now = [NSDate date];
                for (id row in (NSArray *)parsed) {
                    NSDictionary *cleanRow = EZStoreSaleSanitized(row);
                    if (EZStoreSaleIsLive(cleanRow, now)) { liveSale = cleanRow; break; }
                }
            }
        }
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        if (liveSale) {
            [defaults setObject:liveSale forKey:kEZStoreSaleCacheKey];
        } else if (fetchAnswered) {
            // The server answered and no sale is live: clear the cache.
            // A failed fetch must not clear it -- that stripped a live
            // sale from the store on a transient network error and
            // forced a full store rebuild on open. EZCachedActiveStoreSale
            // still checks the sale window, so a kept cache entry for
            // an ended sale is never presented.
            [defaults removeObjectForKey:kEZStoreSaleCacheKey];
        } else {
            liveSale = EZCachedActiveStoreSale();
        }
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(liveSale); });
    }] resume];
}

void EZFetchActivePromo(void (^completion)(NSDictionary *promo)) {
    NSString *urlString = [NSString stringWithFormat:
        @"%@/rest/v1/app_promos?select=id,title,body,button_title,url,starts_at,ends_at,tiers&active=eq.true&order=starts_at.desc&limit=5",
        EZSupabaseURL];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]];
    request.timeoutInterval = 10;
    [request setValue:EZSupabaseAnonKey forHTTPHeaderField:@"apikey"];
    [request setValue:[@"Bearer " stringByAppendingString:EZSupabaseAnonKey] forHTTPHeaderField:@"Authorization"];
    [[[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSDictionary *livePromo = nil;
        if (data && !error) {
            id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([parsed isKindOfClass:[NSArray class]]) {
                NSDate *now = [NSDate date];
                for (id row in (NSArray *)parsed) {
                    NSDictionary *cleanRow = EZStoreSaleSanitized(row);
                    if (EZStoreSaleIsLive(cleanRow, now)) { livePromo = cleanRow; break; }
                }
            }
        }
        if (!livePromo) { if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); }); return; }
        // One-time-only: a promo the signed-in user already tapped
        // through (and claimed) never headlines again. The claim row
        // in promo_tap_claims is the flag \u2014 the tap-claim RPC writes
        // it, and this read retires the card for that user. Dismissing
        // the card writes nothing, so it can show again at a later
        // login. Signed out, or the check fails: show the card as
        // before \u2014 hiding it wrongly would cost the claim entirely.
        NSString *token = [EZAuthManager shared].accessToken;
        NSString *promoID = [livePromo[@"id"] isKindOfClass:[NSString class]] ? livePromo[@"id"] : nil;
        if (token.length == 0 || promoID.length == 0) {
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(livePromo); });
            return;
        }
        // `URLQueryAllowedCharacterSet` leaves `&`, `=`, and `+` unescaped,
        // so a hand-typed promo id containing one would break the `eq.`
        // filter (and fail open, showing an already-claimed card). Slugs
        // only need the RFC 3986 unreserved set — escape everything else.
        NSString *claimURL = [NSString stringWithFormat:
            @"%@/rest/v1/promo_tap_claims?select=promo_id&promo_id=eq.%@",
            EZSupabaseURL, [promoID stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"]]];
        NSMutableURLRequest *claimRequest = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:claimURL]];
        claimRequest.timeoutInterval = 10;
        [claimRequest setValue:EZSupabaseAnonKey forHTTPHeaderField:@"apikey"];
        [claimRequest setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
        [[[NSURLSession sharedSession] dataTaskWithRequest:claimRequest
            completionHandler:^(NSData *claimData, NSURLResponse *claimResponse, NSError *claimError) {
            BOOL claimed = NO;
            if (claimData && !claimError) {
                id parsedClaims = [NSJSONSerialization JSONObjectWithData:claimData options:0 error:nil];
                claimed = [parsedClaims isKindOfClass:[NSArray class]] && [(NSArray *)parsedClaims count] > 0;
            }
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(claimed ? nil : livePromo); });
        }] resume];
    }] resume];
}

void EZFetchActivePromos(void (^completion)(NSArray<NSDictionary *> *promos)) {
    NSString *urlString = [NSString stringWithFormat:
        @"%@/rest/v1/app_promos?select=id,title,body,button_title,url,starts_at,ends_at,tap_coins,tiers&active=eq.true&order=starts_at.desc&limit=20",
        EZSupabaseURL];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]];
    request.timeoutInterval = 10;
    [request setValue:EZSupabaseAnonKey forHTTPHeaderField:@"apikey"];
    [request setValue:[@"Bearer " stringByAppendingString:EZSupabaseAnonKey] forHTTPHeaderField:@"Authorization"];
    [[[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSMutableArray<NSDictionary *> *live = [NSMutableArray array];
        if (data && !error) {
            id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([parsed isKindOfClass:[NSArray class]]) {
                NSDate *now = [NSDate date];
                for (id row in (NSArray *)parsed) {
                    NSDictionary *cleanRow = EZStoreSaleSanitized(row);
                    if ([cleanRow isKindOfClass:[NSDictionary class]] && EZStoreSaleIsLive(cleanRow, now)) [live addObject:cleanRow];
                }
            }
        }
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(live); });
    }] resume];
}

void EZClaimPromoTap(NSString *promoID) {
    NSString *token = [EZAuthManager shared].accessToken;
    if (promoID.length == 0 || token.length == 0) return;
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@/rest/v1/rpc/ez_promo_tap_claim", EZSupabaseURL]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 10;
    [request setValue:EZSupabaseAnonKey forHTTPHeaderField:@"apikey"];
    [request setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"p_promo_id": promoID} options:0 error:nil];
    [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {}] resume];
}
