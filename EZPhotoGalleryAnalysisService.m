//
//  EZPhotoGalleryAnalysisService.m
//  EZCompleteUI
//

#import "EZPhotoGalleryAnalysisService.h"
#import "EZAuthManager.h"
#import "EZSupabaseConfig.h"
#import "helpers.h"
#import "EZAppErrorReporter.h"
#import <UIKit/UIKit.h>
#import <ImageIO/ImageIO.h>

NSNotificationName const EZPhotoGalleryManifestDidChangeNotification =
    @"EZPhotoGalleryManifestDidChangeNotification";

static NSString *const kGalleryManifestFileName = @"gallery-manifest.json";
static NSString *const kGalleryManifestBackupFileName = @"gallery-manifest.backup.json";
static NSString *const kVisionModel = @"gpt-6-luna";
static CGFloat const kAnalysisImageMaximumDimension = 640.0;

static BOOL EZGalleryAnalysisSupportsPath(NSString *path) {
    static NSSet<NSString *> *extensions;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        extensions = [NSSet setWithArray:@[
            @"jpg", @"jpeg", @"png", @"heic", @"heif", @"gif", @"webp", @"tif", @"tiff", @"bmp"
        ]];
    });
    return [extensions containsObject:path.pathExtension.lowercaseString];
}

@interface EZPhotoGalleryAnalysisService ()
@property (nonatomic, strong) dispatch_queue_t manifestQueue;
@property (nonatomic, strong) NSOperationQueue *analysisQueue;
@property (nonatomic, strong) NSMutableSet<NSString *> *inFlightPaths;
// Parsed manifest kept in memory. manifestRootLocked used to re-read and
// re-parse the whole JSON file on every call, and retryQueuedAnalyses
// called it once per gallery file on the serial manifest queue, so the
// gallery's first paint (a dispatch_sync onto that same queue) waited
// behind hundreds of full manifest parses and the Library sat blank for
// over ten seconds on every open. Only touched on manifestQueue.
@property (nonatomic, strong) NSMutableDictionary *cachedManifestRoot;
@property (nonatomic, assign) BOOL retryInFlight;
@end

@implementation EZPhotoGalleryAnalysisService

+ (instancetype)sharedService {
    static EZPhotoGalleryAnalysisService *service;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ service = [[self alloc] initPrivate]; });
    return service;
}

- (instancetype)init {
    return [EZPhotoGalleryAnalysisService sharedService];
}

- (instancetype)initPrivate {
    self = [super init];
    if (self) {
        _manifestQueue = dispatch_queue_create("com.ezcomplete.gallery-manifest", DISPATCH_QUEUE_SERIAL);
        _analysisQueue = [[NSOperationQueue alloc] init];
        // One request at a time keeps imports responsive and avoids charging
        // through an entire imported library all at once.
        _analysisQueue.maxConcurrentOperationCount = 1;
        _analysisQueue.qualityOfService = NSQualityOfServiceUtility;
        _inFlightPaths = [NSMutableSet set];
    }
    return self;
}

- (NSURL *)manifestURL {
    return [NSURL fileURLWithPath:[EZPhotoGalleryDirectory()
        stringByAppendingPathComponent:kGalleryManifestFileName]];
}

- (NSURL *)manifestBackupURL {
    return [NSURL fileURLWithPath:[EZPhotoGalleryDirectory()
        stringByAppendingPathComponent:kGalleryManifestBackupFileName]];
}

// Set once a manifest recovery is reported, so a damaged manifest does not
// file one report per gallery read until the next write heals it.
static BOOL gGalleryManifestRecoveryReported = NO;

- (NSString *)fingerprintForPath:(NSString *)path {
    // A malformed external path should not make a gallery action ask
    // Foundation to construct an unbounded URL/string representation.
    if (path.length == 0 || path.length > 4096) return nil;
    NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    NSNumber *size = attributes[NSFileSize];
    NSDate *modified = attributes[NSFileModificationDate];
    if (!size || !modified) return nil;
    return [NSString stringWithFormat:@"%@|%.6f", size, modified.timeIntervalSince1970];
}

- (NSMutableDictionary *)manifestRootLocked {
    // Callers replace root[@"assets"] with a mutable copy and mutable-copy
    // any entry they change, so handing out a shallow copy of the cached
    // root cannot mutate the cache. writeManifestRootLocked refreshes it.
    if (self.cachedManifestRoot) return [self.cachedManifestRoot mutableCopy];
    NSData *data = [NSData dataWithContentsOfURL:[self manifestURL]];
    if (data.length) {
        id decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([decoded isKindOfClass:[NSDictionary class]]) {
            NSMutableDictionary *root = [decoded mutableCopy];
            if ([root[@"assets"] isKindOfClass:[NSDictionary class]]) {
                self.cachedManifestRoot = root;
                return [root mutableCopy];
            }
        }
    }
    // The manifest is missing, empty, or cannot be decoded. Restore the last
    // good copy instead of starting over: starting over discards every
    // completed summary at once, and the next write would make it permanent.
    // The next successful write heals the main file.
    NSData *backupData = [NSData dataWithContentsOfURL:[self manifestBackupURL]];
    if (backupData.length) {
        id backup = [NSJSONSerialization JSONObjectWithData:backupData options:0 error:nil];
        if ([backup isKindOfClass:[NSDictionary class]] &&
            [backup[@"assets"] isKindOfClass:[NSDictionary class]]) {
            if (!gGalleryManifestRecoveryReported) {
                gGalleryManifestRecoveryReported = YES;
                [EZAppErrorReporter reportSource:@"gallery_manifest" code:@"manifest_restored_from_backup" message:@"Gallery manifest was unreadable; restored the last good copy."];
            }
            self.cachedManifestRoot = [backup mutableCopy];
            return [self.cachedManifestRoot mutableCopy];
        }
    }
    if (!gGalleryManifestRecoveryReported) {
        gGalleryManifestRecoveryReported = YES;
        [EZAppErrorReporter reportSource:@"gallery_manifest" code:@"manifest_unreadable" message:@"Gallery manifest was unreadable and no usable backup exists; starting over."];
    }
    self.cachedManifestRoot = [@{ @"version": @1, @"assets": @{} } mutableCopy];
    return [self.cachedManifestRoot mutableCopy];
}

- (BOOL)writeManifestRootLocked:(NSDictionary *)root {
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:root options:0 error:&error];
    if (!data) {
        EZLogf(EZLogLevelError, @"GALLERY", @"Could not encode gallery manifest: %@", error);
        return NO;
    }
    // Entries are only ever added, never removed, so an empty write over a
    // file that holds entries can only come from the empty-root fallback.
    // Refuse it rather than making a one-time read failure permanent.
    NSDictionary *assets = root[@"assets"];
    if ([assets isKindOfClass:[NSDictionary class]] && assets.count == 0) {
        NSData *existingData = [NSData dataWithContentsOfURL:[self manifestURL]];
        if (existingData.length) {
            id existing = [NSJSONSerialization JSONObjectWithData:existingData options:0 error:nil];
            if ([existing isKindOfClass:[NSDictionary class]] &&
                [existing[@"assets"] isKindOfClass:[NSDictionary class]] &&
                [existing[@"assets"] count] > 0) {
                EZLogf(EZLogLevelError, @"GALLERY", @"Refusing to overwrite a gallery manifest with entries by an empty one");
                [EZAppErrorReporter reportSource:@"gallery_manifest" code:@"manifest_empty_overwrite_refused" message:@"Refused to save an empty gallery manifest over one with entries."];
                return NO;
            }
        }
    }
    BOOL saved = [data writeToURL:[self manifestURL] options:NSDataWritingAtomic error:&error];
    if (saved) self.cachedManifestRoot = [root mutableCopy];
    if (!saved) {
        EZLogf(EZLogLevelError, @"GALLERY", @"Could not save gallery manifest: %@", error);
        return NO;
    }
    // Keep a rolling copy next to the manifest so a damaged file can be
    // restored instead of discarding every completed summary.
    [data writeToURL:[self manifestBackupURL] options:NSDataWritingAtomic error:nil];
    return saved;
}

- (void)postManifestChangeForPath:(NSString *)path {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter]
            postNotificationName:EZPhotoGalleryManifestDidChangeNotification
                          object:self
                        userInfo:@{ @"path": path ?: @"" }];
    });
}

- (UIImage *)analysisImageForPath:(NSString *)path {
    // Decode a thumbnail at the analysis size through ImageIO instead
    // of loading the full image and drawing it down. The old path
    // materialized every pixel of the source -- for an animated GIF,
    // every frame -- on a background queue, so one large gallery item
    // was a several-hundred-megabyte transient and a queue of them
    // kept the CPU decoding at full size for a 640px summary.
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (source) {
        NSDictionary *options = @{
            (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(kAnalysisImageMaximumDimension),
            (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
        };
        CGImageRef imageRef = CGImageSourceCreateThumbnailAtIndex(source, 0,
            (__bridge CFDictionaryRef)options);
        CFRelease(source);
        if (imageRef) {
            UIImage *thumbnail = [UIImage imageWithCGImage:imageRef
                scale:1.0 orientation:UIImageOrientationUp];
            CGImageRelease(imageRef);
            return thumbnail;
        }
    }
    // ImageIO could not thumbnail this file. Fall back to the old
    // full decode so the photo stays analyzable, bounded to this
    // one serial-queue job.
    UIImage *full = [UIImage imageWithContentsOfFile:path];
    if (!full || full.size.width <= 0 || full.size.height <= 0) return nil;
    CGFloat largest = MAX(full.size.width, full.size.height);
    if (largest <= kAnalysisImageMaximumDimension) return full;
    CGFloat scale = kAnalysisImageMaximumDimension / largest;
    CGSize size = CGSizeMake(MAX(1.0, floor(full.size.width * scale)),
                             MAX(1.0, floor(full.size.height * scale)));
    UIGraphicsBeginImageContextWithOptions(size, YES, 1.0);
    [[UIColor blackColor] setFill];
    UIRectFill(CGRectMake(0, 0, size.width, size.height));
    [full drawInRect:CGRectMake(0, 0, size.width, size.height)];
    UIImage *resized = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return resized;
}

- (NSArray<NSString *> *)normalizedTags:(id)rawTags {
    if (![rawTags isKindOfClass:[NSArray class]]) return @[];
    NSMutableOrderedSet<NSString *> *tags = [NSMutableOrderedSet orderedSet];
    for (id rawTag in (NSArray *)rawTags) {
        if (![rawTag isKindOfClass:[NSString class]]) continue;
        NSString *tag = [[(NSString *)rawTag lowercaseString]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (tag.length > 0 && tag.length <= 32) [tags addObject:tag];
        if (tags.count == 12) break;
    }
    return tags.array;
}

- (void)completeAnalysisForPath:(NSString *)path
                    fingerprint:(NSString *)fingerprint
                         summary:(NSString *)summary
                            tags:(NSArray<NSString *> *)tags
                           error:(NSString *)errorMessage {
    dispatch_sync(self.manifestQueue, ^{
        NSMutableDictionary *root = [self manifestRootLocked];
        NSMutableDictionary *assets = [root[@"assets"] mutableCopy] ?: [NSMutableDictionary dictionary];
        NSString *name = path.lastPathComponent;
        NSMutableDictionary *entry = [assets[name] mutableCopy] ?: [NSMutableDictionary dictionary];

        // Do not attach an old answer to a file that was replaced while the
        // request was in flight.
        if (![[self fingerprintForPath:path] isEqualToString:fingerprint]) {
            [self.inFlightPaths removeObject:path];
            return;
        }

        entry[@"file_name"] = name;
        entry[@"fingerprint"] = fingerprint;
        entry[@"model"] = kVisionModel;
        entry[@"updated_at"] = [[NSDate date] description];
        if (summary.length) {
            entry[@"summary"] = summary;
            entry[@"tags"] = tags ?: @[];
            entry[@"status"] = @"complete";
            [entry removeObjectForKey:@"last_error"];
        } else {
            // Leave this retryable. A transient connection error should never
            // permanently make a user's image ineligible for Surprise Me.
            entry[@"status"] = @"queued";
            entry[@"last_error"] = errorMessage ?: @"Analysis unavailable";
        }
        assets[name] = entry;
        root[@"assets"] = assets;
        [self writeManifestRootLocked:root];
        [self.inFlightPaths removeObject:path];
    });
    [self postManifestChangeForPath:path];
}

- (void)performAnalysisForPath:(NSString *)path fingerprint:(NSString *)fingerprint {
    UIImage *image = [self analysisImageForPath:path];
    NSData *jpeg = image ? UIImageJPEGRepresentation(image, 0.68) : nil;
    if (!jpeg.length) {
        [self completeAnalysisForPath:path fingerprint:fingerprint summary:nil tags:nil
                                  error:@"The image could not be prepared for analysis."];
        return;
    }

    if (![EZAuthManager shared].isLoggedIn) {
        [self completeAnalysisForPath:path fingerprint:fingerprint summary:nil tags:nil
                                  error:@"Sign in to analyze gallery photos."];
        return;
    }

    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    [[EZAuthManager shared] getValidAccessToken:^(NSString *token, NSError *tokenError) {
        if (!token.length) {
            [self completeAnalysisForPath:path fingerprint:fingerprint summary:nil tags:nil
                                      error:tokenError.localizedDescription ?: @"Authentication expired."];
            dispatch_semaphore_signal(finished);
            return;
        }

        NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@/functions/v1/ez-image", EZSupabaseURL]];
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
        request.HTTPMethod = @"POST";
        request.timeoutInterval = 50.0;
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [request setValue:[NSString stringWithFormat:@"Bearer %@", token] forHTTPHeaderField:@"Authorization"];
        [request setValue:EZSupabaseAnonKey forHTTPHeaderField:@"apikey"];
        NSDictionary *payload = @{
            @"action": @"analyze",
            @"image_b64": [jpeg base64EncodedStringWithOptions:0],
            @"mime_type": @"image/jpeg",
        };
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];

        NSURLSessionDataTask *task = [[NSURLSession sharedSession]
            dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *networkError) {
            NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
            NSDictionary *result = data.length
                ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSString *summary = [result[@"summary"] isKindOfClass:[NSString class]] ? result[@"summary"] : nil;
            if (summary.length > 220) {
                // Whole composed sequences only: a UTF-16 cut can leave a
                // lone surrogate that JSON encoding then refuses.
                summary = [summary substringWithRange:
                    [summary rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 220)]];
            }
            NSArray<NSString *> *tags = [self normalizedTags:result[@"tags"]];
            NSString *error = networkError.localizedDescription;
            if (!error.length && (http.statusCode < 200 || http.statusCode >= 300)) {
                error = [result[@"error"] isKindOfClass:[NSString class]] ? result[@"error"]
                    : [NSString stringWithFormat:@"Analysis request failed (%ld).", (long)http.statusCode];
            }
            if (!summary.length && !error.length) error = @"The analysis response was incomplete.";
            [self completeAnalysisForPath:path fingerprint:fingerprint summary:summary tags:tags error:error];
            dispatch_semaphore_signal(finished);
        }];
        [task resume];
    }];
    dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
}

- (void)queueAnalysisForPhotoAtPath:(NSString *)path {
    if (!path.length || !EZGalleryAnalysisSupportsPath(path)) return;
    NSString *fingerprint = [self fingerprintForPath:path];
    if (!fingerprint.length) return;
    NSString *pathCopy = [path copy];
    dispatch_async(self.manifestQueue, ^{
        if ([self.inFlightPaths containsObject:pathCopy]) return;
        NSMutableDictionary *root = [self manifestRootLocked];
        NSMutableDictionary *assets = [root[@"assets"] mutableCopy] ?: [NSMutableDictionary dictionary];
        NSString *name = pathCopy.lastPathComponent;
        NSDictionary *existing = assets[name];
        if ([existing[@"fingerprint"] isEqualToString:fingerprint] &&
            [existing[@"status"] isEqualToString:@"complete"]) return;

        NSMutableDictionary *queuedEntry = [existing mutableCopy] ?: [NSMutableDictionary dictionary];
        queuedEntry[@"file_name"] = name;
        queuedEntry[@"fingerprint"] = fingerprint;
        queuedEntry[@"summary"] = [existing[@"summary"] isKindOfClass:[NSString class]] ? existing[@"summary"] : @"";
        queuedEntry[@"tags"] = [existing[@"tags"] isKindOfClass:[NSArray class]] ? existing[@"tags"] : @[];
        queuedEntry[@"status"] = @"queued";
        queuedEntry[@"model"] = kVisionModel;
        queuedEntry[@"updated_at"] = [[NSDate date] description];
        assets[name] = queuedEntry;
        root[@"assets"] = assets;
        [self writeManifestRootLocked:root];
        [self.inFlightPaths addObject:pathCopy];
        [self.analysisQueue addOperationWithBlock:^{
            [self performAnalysisForPath:pathCopy fingerprint:fingerprint];
        }];
        [self postManifestChangeForPath:pathCopy];
    });
}

- (void)recordOrigin:(NSString *)origin forPath:(NSString *)path {
    if (!origin.length || !path.length) return;
    NSString *originCopy = [origin copy];
    NSString *pathCopy = [path copy];
    dispatch_async(self.manifestQueue, ^{
        NSMutableDictionary *root = [self manifestRootLocked];
        NSMutableDictionary *assets = [root[@"assets"] mutableCopy] ?: [NSMutableDictionary dictionary];
        NSString *name = pathCopy.lastPathComponent;
        NSMutableDictionary *entry = [assets[name] mutableCopy] ?: [NSMutableDictionary dictionary];
        NSMutableArray<NSString *> *origins = [NSMutableArray array];
        if ([entry[@"origins"] isKindOfClass:[NSArray class]]) {
            for (id existing in (NSArray *)entry[@"origins"]) {
                if ([existing isKindOfClass:[NSString class]] && [(NSString *)existing length] &&
                    ![origins containsObject:existing]) {
                    [origins addObject:existing];
                }
            }
        }
        if ([entry[@"origin"] isKindOfClass:[NSString class]] &&
            [entry[@"origin"] length] && ![origins containsObject:entry[@"origin"]]) {
            [origins addObject:entry[@"origin"]];
        }
        if ([origins containsObject:originCopy] && entry[@"file_name"]) return;
        [origins addObject:originCopy];
        entry[@"file_name"] = name;
        entry[@"origins"] = [origins copy];
        entry[@"updated_at"] = [[NSDate date] description];
        assets[name] = entry;
        root[@"assets"] = assets;
        [self writeManifestRootLocked:root];
    });
}

- (void)retryQueuedAnalyses {
    // Coalesce: the gallery calls this from viewDidLoad and again from
    // viewWillAppear, and one pass over the directory is enough. The old
    // implementation enqueued one manifest-queue block per file and each
    // block re-parsed the entire manifest, so opening the gallery queued
    // two full-library manifest parses per photo ahead of the Library's
    // own first paint. Now the directory scan and fingerprinting happen
    // off the manifest queue, the manifest is read once, written at most
    // once, and only genuinely queued photos get an analysis operation.
    @synchronized (self) {
        if (self.retryInFlight) return;
        self.retryInFlight = YES;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *directory = EZPhotoGalleryDirectory();
        NSArray<NSString *> *names = [[NSFileManager defaultManager]
            contentsOfDirectoryAtPath:directory error:nil] ?: @[];
        NSMutableDictionary<NSString *, NSString *> *fingerprints =
            [NSMutableDictionary dictionary];
        for (NSString *name in names) {
            NSString *path = [directory stringByAppendingPathComponent:name];
            if (!EZGalleryAnalysisSupportsPath(path)) continue;
            NSString *fingerprint = [self fingerprintForPath:path];
            if (fingerprint.length) fingerprints[path] = fingerprint;
        }
        dispatch_async(self.manifestQueue, ^{
            NSMutableDictionary *root = [self manifestRootLocked];
            NSMutableDictionary *assets = [root[@"assets"] mutableCopy]
                ?: [NSMutableDictionary dictionary];
            NSMutableArray<NSString *> *toAnalyze = [NSMutableArray array];
            BOOL changed = NO;
            for (NSString *path in fingerprints) {
                if ([self.inFlightPaths containsObject:path]) continue;
                NSString *name = path.lastPathComponent;
                NSDictionary *existing = assets[name];
                NSString *fingerprint = fingerprints[path];
                if ([existing[@"fingerprint"] isEqualToString:fingerprint] &&
                    [existing[@"status"] isEqualToString:@"complete"]) continue;
                NSMutableDictionary *queuedEntry = [existing mutableCopy]
                    ?: [NSMutableDictionary dictionary];
                queuedEntry[@"file_name"] = name;
                queuedEntry[@"fingerprint"] = fingerprint;
                queuedEntry[@"summary"] =
                    [existing[@"summary"] isKindOfClass:[NSString class]]
                        ? existing[@"summary"] : @"";
                queuedEntry[@"tags"] =
                    [existing[@"tags"] isKindOfClass:[NSArray class]]
                        ? existing[@"tags"] : @[];
                queuedEntry[@"status"] = @"queued";
                queuedEntry[@"model"] = kVisionModel;
                queuedEntry[@"updated_at"] = [[NSDate date] description];
                assets[name] = queuedEntry;
                [self.inFlightPaths addObject:path];
                [toAnalyze addObject:path];
                changed = YES;
            }
            if (changed) {
                root[@"assets"] = assets;
                [self writeManifestRootLocked:root];
            }
            for (NSString *path in toAnalyze) {
                NSString *fingerprint = fingerprints[path];
                [self.analysisQueue addOperationWithBlock:^{
                    [self performAnalysisForPath:path fingerprint:fingerprint];
                }];
                [self postManifestChangeForPath:path];
            }
            @synchronized (self) { self.retryInFlight = NO; }
        });
    });
}

- (NSDictionary<NSString *,id> *)manifestEntryForPath:(NSString *)path {
    if (!path.length) return nil;
    NSString *fingerprint = [self fingerprintForPath:path];
    if (!fingerprint.length) return nil;
    __block NSDictionary *entry = nil;
    dispatch_sync(self.manifestQueue, ^{
        NSDictionary *assets = [self manifestRootLocked][@"assets"];
        NSDictionary *candidate = [assets[path.lastPathComponent] isKindOfClass:[NSDictionary class]]
            ? assets[path.lastPathComponent] : nil;
        if ([candidate[@"fingerprint"] isEqualToString:fingerprint]) entry = [candidate copy];
    });
    return entry;
}

- (NSDictionary<NSString *,NSDictionary<NSString *,id> *> *)manifestEntriesForPaths:(NSArray<NSString *> *)paths {
    if (paths.count == 0) return @{};
    __block NSDictionary<NSString *, NSDictionary<NSString *, id> *> *entries = nil;
    dispatch_sync(self.manifestQueue, ^{
        NSDictionary *assets = [self manifestRootLocked][@"assets"];
        NSMutableDictionary *result = [NSMutableDictionary dictionary];
        for (NSString *path in paths) {
            if (![path isKindOfClass:[NSString class]] || path.length == 0) continue;
            NSDictionary *entry = [assets[path.lastPathComponent] isKindOfClass:[NSDictionary class]]
                ? assets[path.lastPathComponent] : nil;
            if (!entry) continue;
            // Surprise Me needs only the state and classification, not the
            // summary/fingerprint payload for every image in the library.
            NSMutableArray<NSString *> *origins = [NSMutableArray array];
            if ([entry[@"origins"] isKindOfClass:[NSArray class]]) {
                for (id origin in (NSArray *)entry[@"origins"]) {
                    if ([origin isKindOfClass:[NSString class]] && [(NSString *)origin length]) {
                        [origins addObject:origin];
                    }
                }
            }
            if ([entry[@"origin"] isKindOfClass:[NSString class]] &&
                [entry[@"origin"] length] && ![origins containsObject:entry[@"origin"]]) {
                [origins addObject:entry[@"origin"]];
            }
            result[path] = @{
                @"status": [entry[@"status"] isKindOfClass:[NSString class]] ? entry[@"status"] : @"",
                @"tags": [entry[@"tags"] isKindOfClass:[NSArray class]] ? entry[@"tags"] : @[],
                @"origins": [origins copy],
            };
        }
        entries = [result copy];
    });
    return entries ?: @{};
}

- (NSDictionary<NSString *,NSDictionary<NSString *,id> *> *)manifestDescriptionsForPaths:(NSArray<NSString *> *)paths {
    if (paths.count == 0) return @{};
    // Fingerprint every candidate first (one stat per path), then read
    // the manifest once and keep only entries describing the exact
    // bytes currently on disk.
    NSMutableDictionary<NSString *, NSString *> *fingerprints = [NSMutableDictionary dictionary];
    for (NSString *path in paths) {
        if (![path isKindOfClass:[NSString class]] || path.length == 0) continue;
        NSString *fingerprint = [self fingerprintForPath:path];
        if (fingerprint.length) fingerprints[path] = fingerprint;
    }
    if (fingerprints.count == 0) return @{};
    __block NSDictionary<NSString *, NSDictionary<NSString *, id> *> *descriptions = nil;
    dispatch_sync(self.manifestQueue, ^{
        NSDictionary *assets = [self manifestRootLocked][@"assets"];
        NSMutableDictionary *result = [NSMutableDictionary dictionary];
        for (NSString *path in fingerprints) {
            NSDictionary *entry = [assets[path.lastPathComponent] isKindOfClass:[NSDictionary class]]
                ? assets[path.lastPathComponent] : nil;
            if (![entry[@"fingerprint"] isEqualToString:fingerprints[path]]) continue;
            NSString *summary = [entry[@"summary"] isKindOfClass:[NSString class]] ? entry[@"summary"] : @"";
            if (summary.length > 220) {
                // Whole composed sequences only: a UTF-16 cut can leave a
                // lone surrogate that JSON encoding then refuses.
                summary = [summary substringWithRange:
                    [summary rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 220)]];
            }
            NSMutableArray<NSString *> *tags = [NSMutableArray array];
            if ([entry[@"tags"] isKindOfClass:[NSArray class]]) {
                for (id tag in (NSArray *)entry[@"tags"]) {
                    if ([tag isKindOfClass:[NSString class]] && [(NSString *)tag length] > 0) {
                        [tags addObject:tag];
                    }
                    if (tags.count == 12) break;
                }
            }
            result[path] = @{
                @"summary": summary,
                @"tags": [tags copy],
                @"status": [entry[@"status"] isKindOfClass:[NSString class]] ? entry[@"status"] : @"",
            };
        }
        descriptions = [result copy];
    });
    return descriptions ?: @{};
}

@end
