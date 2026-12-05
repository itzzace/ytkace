#import "VOTClient.h"
#import "../Downloads/DownloadLog.h"

#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonHMAC.h>

NSErrorDomain const YTKACEVOTErrorDomain = @"YTKACEVOT";

// Values the Yandex API checks. They change when Yandex Browser updates, so
// they can be overridden from the preferences without a new build.
static NSString *const YTKACEVOTHost = @"api.browser.yandex.ru";
static NSString *const YTKACEVOTDefaultHMAC = @"bt8xH3VOlb4mqf0nqAibnDOoiPlXsisf";
static NSString *const YTKACEVOTDefaultComponentVersion = @"26.11.1.1124";
static NSString *const YTKACEVOTUserAgent =
    @"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) "
    @"Chrome/154.0.0.0 YaBrowser/26.11.0.0 Safari/537.36";
static NSString *const YTKACEVOTHMACKey = @"YTKACE.Preference.VOT.HMAC";
static NSString *const YTKACEVOTVersionKey = @"YTKACE.Preference.VOT.ComponentVersion";
static NSString *const YTKACEVOTModule = @"video-translation";

static NSString *YTKACEVOTHMAC(void) {
    NSString *value = [NSUserDefaults.standardUserDefaults stringForKey:YTKACEVOTHMACKey];
    return value.length != 0 ? value : YTKACEVOTDefaultHMAC;
}

static NSString *YTKACEVOTComponentVersion(void) {
    NSString *value = [NSUserDefaults.standardUserDefaults stringForKey:YTKACEVOTVersionKey];
    return value.length != 0 ? value : YTKACEVOTDefaultComponentVersion;
}

#pragma mark - Protobuf (just what this protocol needs)

static void YTKACEPBVarint(NSMutableData *data, uint64_t value) {
    while (value >= 0x80) {
        uint8_t byte = (uint8_t)(value | 0x80);
        [data appendBytes:&byte length:1];
        value >>= 7;
    }
    uint8_t last = (uint8_t)value;
    [data appendBytes:&last length:1];
}

static void YTKACEPBTag(NSMutableData *data, uint32_t field, uint32_t wireType) {
    YTKACEPBVarint(data, ((uint64_t)field << 3) | wireType);
}

// proto3: a field holding its default value is not written.
static void YTKACEPBString(NSMutableData *data, uint32_t field, NSString *value) {
    if (value.length == 0) return;
    NSData *bytes = [value dataUsingEncoding:NSUTF8StringEncoding];
    YTKACEPBTag(data, field, 2);
    YTKACEPBVarint(data, bytes.length);
    [data appendData:bytes];
}

static void YTKACEPBBool(NSMutableData *data, uint32_t field, BOOL value) {
    if (!value) return;
    YTKACEPBTag(data, field, 0);
    YTKACEPBVarint(data, 1);
}

static void YTKACEPBInt(NSMutableData *data, uint32_t field, int32_t value) {
    if (value == 0) return;
    YTKACEPBTag(data, field, 0);
    // negative int32 values take ten bytes, like protobuf does
    YTKACEPBVarint(data, (uint64_t)(int64_t)value);
}

static void YTKACEPBDouble(NSMutableData *data, uint32_t field, double value) {
    if (value == 0.0) return;
    YTKACEPBTag(data, field, 1);
    uint64_t bits;
    memcpy(&bits, &value, sizeof(bits));
    uint8_t bytes[8];
    for (int index = 0; index < 8; index++) bytes[index] = (uint8_t)(bits >> (8 * index));
    [data appendBytes:bytes length:8];
}

static void YTKACEPBMessage(NSMutableData *data, uint32_t field, NSData *message) {
    YTKACEPBTag(data, field, 2);
    YTKACEPBVarint(data, message.length);
    [data appendData:message];
}

// Field number -> NSNumber (varint, fixed) or NSData (length-delimited).
static NSDictionary<NSNumber *, id> *YTKACEPBParse(NSData *data) {
    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger length = data.length;
    __block NSUInteger index = 0;

    BOOL (^readVarint)(uint64_t *) = ^BOOL(uint64_t *out) {
        uint64_t result = 0;
        for (int shift = 0; shift < 64; shift += 7) {
            if (index >= length) return NO;
            uint8_t byte = bytes[index++];
            result |= (uint64_t)(byte & 0x7F) << shift;
            if ((byte & 0x80) == 0) {
                *out = result;
                return YES;
            }
        }
        return NO;
    };

    while (index < length) {
        uint64_t tag = 0;
        if (!readVarint(&tag)) return nil;
        NSNumber *field = @(tag >> 3);
        switch (tag & 7) {
            case 0: {
                uint64_t value = 0;
                if (!readVarint(&value)) return nil;
                fields[field] = @(value);
                break;
            }
            case 1: {
                if (index + 8 > length) return nil;
                uint64_t bits = 0;
                for (int shift = 0; shift < 8; shift++) bits |= (uint64_t)bytes[index + shift] << (8 * shift);
                double value;
                memcpy(&value, &bits, sizeof(value));
                fields[field] = @(value);
                index += 8;
                break;
            }
            case 2: {
                uint64_t size = 0;
                if (!readVarint(&size) || size > length - index) return nil;
                fields[field] = [data subdataWithRange:NSMakeRange(index, (NSUInteger)size)];
                index += (NSUInteger)size;
                break;
            }
            case 5: {
                if (index + 4 > length) return nil;
                index += 4;
                break;
            }
            default:
                return nil;
        }
    }
    return fields;
}

static NSString *YTKACEPBStringField(NSDictionary<NSNumber *, id> *fields, NSUInteger number) {
    id value = fields[@(number)];
    if (![value isKindOfClass:NSData.class]) return nil;
    return [[NSString alloc] initWithData:value encoding:NSUTF8StringEncoding];
}

#pragma mark - Result

@implementation YTKACEVOTResult
@end

#pragma mark - Client

@interface YTKACEVOTClient ()
@property(nonatomic, strong) NSURLSession *session;
@property(nonatomic, copy) NSString *sessionUUID;
@property(nonatomic, copy) NSString *sessionSecret;
@property(nonatomic, assign) NSTimeInterval sessionExpiry;
@property(nonatomic, strong) dispatch_queue_t stateQueue;
@end

@implementation YTKACEVOTClient

+ (instancetype)sharedClient {
    static YTKACEVOTClient *client;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ client = [YTKACEVOTClient new]; });
    return client;
}

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        configuration.timeoutIntervalForRequest = 30.0;
        configuration.HTTPCookieStorage = nil;
        _session = [NSURLSession sessionWithConfiguration:configuration];
        _stateQueue = dispatch_queue_create("ytkace.vot.state", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

#pragma mark Protocol

+ (NSData *)encodeSessionRequestWithUUID:(NSString *)uuid module:(NSString *)module {
    NSMutableData *body = [NSMutableData data];
    YTKACEPBString(body, 1, uuid);
    YTKACEPBString(body, 2, module);
    return body;
}

// Field numbers follow vot.js' yandex.proto (VideoTranslationRequest).
+ (NSData *)encodeTranslationRequestWithURL:(NSString *)url
                                   duration:(double)duration
                             sourceLanguage:(NSString *)sourceLanguage
                             targetLanguage:(NSString *)targetLanguage
                               firstRequest:(BOOL)firstRequest {
    NSMutableData *body = [NSMutableData data];
    YTKACEPBString(body, 3, url);
    YTKACEPBBool(body, 5, firstRequest);
    YTKACEPBDouble(body, 6, duration);
    YTKACEPBBool(body, 7, YES);
    YTKACEPBString(body, 8, sourceLanguage);
    YTKACEPBString(body, 14, targetLanguage);
    YTKACEPBBool(body, 15, YES);
    YTKACEPBInt(body, 16, 2);
    return body;
}

+ (nullable YTKACEVOTResult *)decodeTranslationResponse:(NSData *)data {
    NSDictionary<NSNumber *, id> *fields = YTKACEPBParse(data);
    if (fields == nil) return nil;
    YTKACEVOTResult *result = [YTKACEVOTResult new];
    result.audioURL = YTKACEPBStringField(fields, 1);
    result.status = (YTKACEVOTStatus)[fields[@4] integerValue];
    id remaining = fields[@5];
    result.remainingSeconds = [remaining isKindOfClass:NSNumber.class] ? [remaining integerValue] : -1;
    result.translationID = YTKACEPBStringField(fields, 7);
    result.detectedLanguage = YTKACEPBStringField(fields, 8);
    result.message = YTKACEPBStringField(fields, 9);
    return result;
}

+ (NSString *)hexHMACSHA256:(NSData *)data key:(NSString *)key {
    NSData *keyData = [key dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, keyData.bytes, keyData.length, data.bytes, data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int index = 0; index < CC_SHA256_DIGEST_LENGTH; index++) [hex appendFormat:@"%02x", digest[index]];
    return hex;
}

static NSString *YTKACEVOTNewUUID(void) {
    static const char digits[] = "0123456789ABCDEF";
    char buffer[33];
    for (int index = 0; index < 32; index++) buffer[index] = digits[arc4random_uniform(16)];
    buffer[32] = 0;
    return [NSString stringWithUTF8String:buffer];
}

#pragma mark Transport

- (NSError *)errorWithCode:(NSInteger)code text:(NSString *)text {
    return [NSError errorWithDomain:YTKACEVOTErrorDomain code:code
                           userInfo:@{NSLocalizedDescriptionKey: text}];
}

- (void)send:(NSData *)body
        path:(NSString *)path
      method:(NSString *)method
 contentType:(NSString *)contentType
     headers:(NSDictionary<NSString *, NSString *> *)headers
  completion:(void (^)(NSData *_Nullable data, NSError *_Nullable error))completion {
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://%@%@", YTKACEVOTHost, path]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = method;
    request.HTTPBody = body;
    [request setValue:YTKACEVOTUserAgent forHTTPHeaderField:@"User-Agent"];
    [request setValue:contentType forHTTPHeaderField:@"Content-Type"];
    [request setValue:contentType forHTTPHeaderField:@"Accept"];
    [request setValue:@"en" forHTTPHeaderField:@"Accept-Language"];
    [request setValue:@"no-cache" forHTTPHeaderField:@"Pragma"];
    [request setValue:@"no-cache" forHTTPHeaderField:@"Cache-Control"];
    [headers enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, __unused BOOL *stop) {
        [request setValue:value forHTTPHeaderField:key];
    }];
    NSURLSessionDataTask *task = [self.session dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if (error != nil) {
                completion(nil, error);
                return;
            }
            NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
                ? ((NSHTTPURLResponse *)response).statusCode : 0;
            if (status != 200) {
                completion(nil, [self errorWithCode:status
                    text:[NSString stringWithFormat:@"Yandex answered HTTP %ld", (long)status]]);
                return;
            }
            completion(data ?: NSData.data, nil);
        }];
    [task resume];
}

// The session secret lives for `expires` seconds.
- (void)withSession:(void (^)(NSString *_Nullable uuid, NSString *_Nullable secret, NSError *_Nullable error))block {
    __block NSString *uuid, *secret;
    dispatch_sync(self.stateQueue, ^{
        if (self.sessionSecret.length != 0 && self.sessionExpiry > NSDate.date.timeIntervalSince1970 + 30.0) {
            uuid = self.sessionUUID;
            secret = self.sessionSecret;
        }
    });
    if (secret != nil) {
        block(uuid, secret, nil);
        return;
    }
    NSString *newUUID = YTKACEVOTNewUUID();
    NSData *body = [YTKACEVOTClient encodeSessionRequestWithUUID:newUUID module:YTKACEVOTModule];
    NSDictionary *headers = @{@"Vtrans-Signature": [YTKACEVOTClient hexHMACSHA256:body key:YTKACEVOTHMAC()]};
    [self send:body path:@"/session/create" method:@"POST" contentType:@"application/x-protobuf"
       headers:headers completion:^(NSData *data, NSError *error) {
        if (error != nil) {
            block(nil, nil, error);
            return;
        }
        NSDictionary<NSNumber *, id> *fields = YTKACEPBParse(data);
        NSString *key = YTKACEPBStringField(fields, 1);
        NSInteger expires = [fields[@2] integerValue];
        if (key.length == 0) {
            block(nil, nil, [self errorWithCode:-1 text:@"Yandex did not open a session"]);
            return;
        }
        dispatch_sync(self.stateQueue, ^{
            self.sessionUUID = newUUID;
            self.sessionSecret = key;
            self.sessionExpiry = NSDate.date.timeIntervalSince1970 + (expires > 0 ? expires : 3600);
        });
        block(newUUID, key, nil);
    }];
}

- (void)invalidateSession {
    dispatch_sync(self.stateQueue, ^{
        self.sessionSecret = nil;
        self.sessionExpiry = 0;
    });
}

// Headers of a signed "Vtrans" request.
- (NSDictionary<NSString *, NSString *> *)signedHeadersForBody:(NSData *)body
                                                          path:(NSString *)path
                                                          uuid:(NSString *)uuid
                                                        secret:(NSString *)secret {
    NSString *token = [NSString stringWithFormat:@"%@:%@:%@", uuid, path, YTKACEVOTComponentVersion()];
    NSString *tokenSign = [YTKACEVOTClient hexHMACSHA256:[token dataUsingEncoding:NSUTF8StringEncoding]
                                                      key:YTKACEVOTHMAC()];
    return @{
        @"Vtrans-Signature": [YTKACEVOTClient hexHMACSHA256:body key:YTKACEVOTHMAC()],
        @"Sec-Vtrans-Sk": secret,
        @"Sec-Vtrans-Token": [NSString stringWithFormat:@"%@:%@", tokenSign, token],
    };
}

#pragma mark API

- (void)translateVideoID:(NSString *)videoID
                duration:(double)duration
          sourceLanguage:(NSString *)sourceLanguage
          targetLanguage:(NSString *)targetLanguage
            firstRequest:(BOOL)firstRequest
              completion:(YTKACEVOTCompletion)completion {
    NSString *videoURL = [@"https://youtu.be/" stringByAppendingString:videoID];
    NSData *body = [YTKACEVOTClient encodeTranslationRequestWithURL:videoURL
                                                           duration:duration > 0.0 ? duration : 310.0
                                                     sourceLanguage:sourceLanguage
                                                     targetLanguage:targetLanguage
                                                       firstRequest:firstRequest];
    NSString *path = @"/video-translation/translate";
    [self withSession:^(NSString *uuid, NSString *secret, NSError *sessionError) {
        if (sessionError != nil) {
            completion(nil, sessionError);
            return;
        }
        NSDictionary *headers = [self signedHeadersForBody:body path:path uuid:uuid secret:secret];
        [self send:body path:path method:@"POST" contentType:@"application/x-protobuf"
           headers:headers completion:^(NSData *data, NSError *error) {
            if (error != nil) {
                // an expired or refused session: the next call opens a new one
                if ([error.domain isEqualToString:YTKACEVOTErrorDomain]) [self invalidateSession];
                completion(nil, error);
                return;
            }
            YTKACEVOTResult *result = [YTKACEVOTClient decodeTranslationResponse:data];
            if (result == nil) {
                completion(nil, [self errorWithCode:-2 text:@"Unreadable answer from Yandex"]);
                return;
            }
            YTKACEDebugLog(@"vot", @"translate %@ status=%ld remaining=%ld url=%d", videoID,
                           (long)result.status, (long)result.remainingSeconds, result.audioURL.length != 0);
            completion(result, nil);
        }];
    }];
}

- (void)sendFailedAudioForVideoID:(NSString *)videoID
                    translationID:(NSString *)translationID
                       completion:(void (^)(NSError *_Nullable error))completion {
    NSString *videoURL = [@"https://youtu.be/" stringByAppendingString:videoID];
    NSData *json = [NSJSONSerialization dataWithJSONObject:@{@"video_url": videoURL} options:0 error:nil];
    [self send:json path:@"/video-translation/fail-audio-js" method:@"PUT"
   contentType:@"application/json" headers:@{} completion:^(__unused NSData *data, NSError *error) {
        if (error != nil) {
            completion(error);
            return;
        }
        // AudioBufferObject: an empty file and the fake file id the extension uses
        NSMutableData *audioInfo = [NSMutableData data];
        YTKACEPBString(audioInfo, 1, [NSString stringWithFormat:@"fallback-empty-audio:video-translation:%@", videoID]);
        NSMutableData *body = [NSMutableData data];
        YTKACEPBString(body, 1, translationID);
        YTKACEPBString(body, 2, videoURL);
        YTKACEPBMessage(body, 6, audioInfo);
        NSString *path = @"/video-translation/audio";
        [self withSession:^(NSString *uuid, NSString *secret, NSError *sessionError) {
            if (sessionError != nil) {
                completion(sessionError);
                return;
            }
            NSDictionary *headers = [self signedHeadersForBody:body path:path uuid:uuid secret:secret];
            [self send:body path:path method:@"PUT" contentType:@"application/x-protobuf"
               headers:headers completion:^(__unused NSData *audioData, NSError *audioError) {
                completion(audioError);
            }];
        }];
    }];
}

@end
