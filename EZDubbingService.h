#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// NSError userInfo key carrying the server's machine-readable error code
/// (e.g. @"export_requires_purchase" on the 402 signed-url denial), when
/// the response included one. The HTTP status stays in error.code.
extern NSString * const EZDubbingServerCodeKey;

/// Authenticated client for the server-priced Dubbing V1 endpoint.
/// Callbacks always run on the main queue. The caller must persist a fresh
/// job ID before starting and reuse it with identical audio and language if
/// the response is lost; never create a second ID for an uncertain request.
@interface EZDubbingService : NSObject
+ (instancetype)sharedService;
- (void)startJob:(NSString *)jobID language:(NSString *)language wavURL:(NSURL *)wavURL
      completion:(void (^)(NSDictionary * _Nullable result, NSError * _Nullable error))completion;
- (void)fetchStatus:(NSString *)jobID completion:(void (^)(NSDictionary * _Nullable job, NSError * _Nullable error))completion;
- (void)fetchLibrary:(void (^)(NSArray<NSDictionary *> * _Nullable jobs, NSError * _Nullable error))completion;
- (void)fetchDownloadURL:(NSString *)jobID completion:(void (^)(NSURL * _Nullable url, NSError * _Nullable error))completion;
@end

NS_ASSUME_NONNULL_END
