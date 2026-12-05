#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Client for Yandex's video voice-over translation (the service behind Yandex
// Browser's "Translate video"). The wire format and request signing follow
// FOSWLY/vot.js (MIT): protobuf bodies, an HMAC-SHA256 signature and a
// per-session secret. The protocol is unofficial and can change at any time.

typedef NS_ENUM(NSInteger, YTKACEVOTStatus) {
    YTKACEVOTStatusFailed = 0,
    YTKACEVOTStatusFinished = 1,
    YTKACEVOTStatusWaiting = 2,
    YTKACEVOTStatusLongWaiting = 3,
    YTKACEVOTStatusPartContent = 5,
    YTKACEVOTStatusAudioRequested = 6,
    YTKACEVOTStatusSessionRequired = 7,
};

@interface YTKACEVOTResult : NSObject
@property(nonatomic, assign) YTKACEVOTStatus status;
@property(nonatomic, copy, nullable) NSString *audioURL;
@property(nonatomic, assign) NSInteger remainingSeconds;
@property(nonatomic, copy, nullable) NSString *translationID;
@property(nonatomic, copy, nullable) NSString *detectedLanguage;
@property(nonatomic, copy, nullable) NSString *message;
@end

FOUNDATION_EXPORT NSErrorDomain const YTKACEVOTErrorDomain;

typedef void (^YTKACEVOTCompletion)(YTKACEVOTResult *_Nullable result, NSError *_Nullable error);

@interface YTKACEVOTClient : NSObject

+ (instancetype)sharedClient;

// One translate request. Call again (after `remainingSeconds`) until the
// status is Finished and `audioURL` is set.
- (void)translateVideoID:(NSString *)videoID
                duration:(double)duration
          sourceLanguage:(NSString *)sourceLanguage
          targetLanguage:(NSString *)targetLanguage
            firstRequest:(BOOL)firstRequest
              completion:(YTKACEVOTCompletion)completion;

// Yandex asks new videos for their audio. Sending the same empty "failed
// audio" answer the extension sends makes it fetch the video itself.
- (void)sendFailedAudioForVideoID:(NSString *)videoID
                    translationID:(NSString *)translationID
                       completion:(void (^)(NSError *_Nullable error))completion;

// Protocol pieces, exposed for tests.
+ (NSData *)encodeTranslationRequestWithURL:(NSString *)url
                                   duration:(double)duration
                             sourceLanguage:(NSString *)sourceLanguage
                             targetLanguage:(NSString *)targetLanguage
                               firstRequest:(BOOL)firstRequest;
+ (NSData *)encodeSessionRequestWithUUID:(NSString *)uuid module:(NSString *)module;
+ (nullable YTKACEVOTResult *)decodeTranslationResponse:(NSData *)data;
+ (NSString *)hexHMACSHA256:(NSData *)data key:(NSString *)key;

@end

NS_ASSUME_NONNULL_END
