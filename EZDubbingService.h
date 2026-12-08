#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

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
