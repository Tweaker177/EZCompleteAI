#import "EZDubbingService.h"
#import "EZAuthManager.h"
#import "EZSupabaseConfig.h"
#import "EZEntitlementManager.h"

NSString * const EZDubbingServerCodeKey = @"EZDubbingServerCode";

static NSString * const EZDubbingErrorDomain = @"EZDubbingService";
static const NSUInteger EZDubbingMaxWAVBytes = 44 + 16000 * 2 * 600;

static NSError *EZDubbingError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:EZDubbingErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey: message}];
}

@implementation EZDubbingService

+ (instancetype)sharedService {
    static EZDubbingService *service;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ service = [[self alloc] init]; });
    return service;
}

- (void)sendData:(NSData *)body contentType:(NSString *)contentType timeout:(NSTimeInterval)timeout
      completion:(void (^)(NSDictionary *, NSError *))completion {
    [[EZAuthManager shared] getValidAccessToken:^(NSString *token, NSError *authError) {
        if (!token.length) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, authError ?: EZDubbingError(401, @"Please sign in to use dubbing.")); });
            return;
        }
        NSURL *url = [NSURL URLWithString:[EZSupabaseURL stringByAppendingString:@"/functions/v1/ez-dubbing"]];
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:timeout];
        request.HTTPMethod = @"POST";
        request.HTTPBody = body;
        [request setValue:contentType forHTTPHeaderField:@"Content-Type"];
        [request setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"];
        [request setValue:EZSupabaseAnonKey forHTTPHeaderField:@"apikey"];
        [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *networkError) {
            NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            id parsed = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSDictionary *json = [parsed isKindOfClass:NSDictionary.class] ? parsed : nil;
            NSError *error = networkError;
            if (!error && (status < 200 || status >= 300)) {
                NSString *message = [json[@"message"] isKindOfClass:NSString.class] ? json[@"message"] : @"The dubbing service could not complete the request.";
                // Keep the machine-readable code (e.g. the 402
                // export_requires_purchase denial) alongside the human
                // message so callers can show the paywall, not raw text.
                NSString *serverCode = [json[@"code"] isKindOfClass:NSString.class] ? json[@"code"] : nil;
                NSMutableDictionary *userInfo =
                    [@{NSLocalizedDescriptionKey: message} mutableCopy];
                if (serverCode.length) userInfo[EZDubbingServerCodeKey] = serverCode;
                error = [NSError errorWithDomain:EZDubbingErrorDomain
                                            code:status
                                        userInfo:userInfo];
            } else if (!error && (!json || ![json[@"success"] isEqual:@YES])) {
                error = EZDubbingError(0, @"The dubbing service returned an unexpected response. Check the job before retrying.");
            }
            NSError *resultError = error;
            dispatch_async(dispatch_get_main_queue(), ^{ completion(resultError ? nil : json, resultError); });
        }] resume];
    }];
}

- (void)sendJSON:(NSDictionary *)payload completion:(void (^)(NSDictionary *, NSError *))completion {
    NSError *error = nil;
    NSData *body = [NSJSONSerialization dataWithJSONObject:payload options:0 error:&error];
    if (!body) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, error ?: EZDubbingError(0, @"Could not prepare the request.")); });
        return;
    }
    [self sendData:body contentType:@"application/json" timeout:180 completion:completion];
}

- (void)startJob:(NSString *)jobID language:(NSString *)language wavURL:(NSURL *)wavURL
      completion:(void (^)(NSDictionary *, NSError *))completion {
    if (!completion) return;
    if (![[NSUUID alloc] initWithUUIDString:jobID] || !wavURL.isFileURL || language.length < 2 || language.length > 3 ||
        [language rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz"] invertedSet]].location != NSNotFound) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, EZDubbingError(0, @"Choose valid audio and a target language.")); });
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *readError = nil;
        NSNumber *size = nil;
        [wavURL getResourceValue:&size forKey:NSURLFileSizeKey error:&readError];
        if (!size || size.unsignedLongLongValue < 46 || size.unsignedLongLongValue > EZDubbingMaxWAVBytes) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, readError ?: EZDubbingError(0, @"Prepared audio must be 10 minutes or shorter.")); });
            return;
        }
        NSData *wav = [NSData dataWithContentsOfURL:wavURL options:NSDataReadingMappedIfSafe error:&readError];
        if (!wav || wav.length != size.unsignedLongLongValue) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, readError ?: EZDubbingError(0, @"Could not read the prepared audio.")); });
            return;
        }
        NSString *boundary = [@"EZDubbing" stringByAppendingString:NSUUID.UUID.UUIDString];
        NSMutableData *body = [NSMutableData data];
        void (^field)(NSString *, NSString *) = ^(NSString *name, NSString *value) {
            [body appendData:[[NSString stringWithFormat:@"--%@\r\nContent-Disposition: form-data; name=\"%@\"\r\n\r\n%@\r\n", boundary, name, value] dataUsingEncoding:NSUTF8StringEncoding]];
        };
        field(@"action", @"start");
        field(@"job_id", jobID.lowercaseString);
        field(@"target_language", language);
        [body appendData:[[NSString stringWithFormat:@"--%@\r\nContent-Disposition: form-data; name=\"file\"; filename=\"source.wav\"\r\nContent-Type: audio/wav\r\n\r\n", boundary] dataUsingEncoding:NSUTF8StringEncoding]];
        [body appendData:wav];
        [body appendData:[[NSString stringWithFormat:@"\r\n--%@--\r\n", boundary] dataUsingEncoding:NSUTF8StringEncoding]];
        [self sendData:body contentType:[NSString stringWithFormat:@"multipart/form-data; boundary=%@", boundary] timeout:180 completion:^(NSDictionary *json, NSError *error) {
            if (!error && [json[@"balance"] isKindOfClass:NSNumber.class]) [[EZEntitlementManager shared] applyKnownBalance:[json[@"balance"] integerValue]];
            completion(json, error);
        }];
    });
}

- (void)fetchStatus:(NSString *)jobID completion:(void (^)(NSDictionary *, NSError *))completion {
    if (!completion) return;
    [self sendJSON:@{@"action": @"status", @"job_id": jobID ?: @""} completion:^(NSDictionary *json, NSError *error) {
        NSDictionary *job = [json[@"job"] isKindOfClass:NSDictionary.class] ? json[@"job"] : nil;
        completion(job, error ?: (job ? nil : EZDubbingError(0, @"Invalid job response.")));
    }];
}

- (void)fetchLibrary:(void (^)(NSArray<NSDictionary *> *, NSError *))completion {
    if (!completion) return;
    [self sendJSON:@{@"action": @"library"} completion:^(NSDictionary *json, NSError *error) {
        NSArray *jobs = [json[@"jobs"] isKindOfClass:NSArray.class] ? json[@"jobs"] : nil;
        if (jobs) for (id job in jobs) if (![job isKindOfClass:NSDictionary.class]) { jobs = nil; break; }
        completion(jobs, error ?: (jobs ? nil : EZDubbingError(0, @"Invalid dubbing library response.")));
    }];
}

- (void)fetchDownloadURL:(NSString *)jobID completion:(void (^)(NSURL *, NSError *))completion {
    if (!completion) return;
    [self sendJSON:@{@"action": @"signed_url", @"job_id": jobID ?: @""} completion:^(NSDictionary *json, NSError *error) {
        NSString *value = [json[@"url"] isKindOfClass:NSString.class] ? json[@"url"] : nil;
        NSURL *url = value ? [NSURL URLWithString:value] : nil;
        NSURL *base = [NSURL URLWithString:EZSupabaseURL];
        if (![url.scheme.lowercaseString isEqualToString:@"https"] || ![url.host.lowercaseString isEqualToString:base.host.lowercaseString] || url.user.length || url.password.length) url = nil;
        completion(url, error ?: (url ? nil : EZDubbingError(0, @"Invalid dubbing download URL.")));
    }];
}
@end
