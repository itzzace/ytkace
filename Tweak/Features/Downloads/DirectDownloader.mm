#import "DirectDownloader.h"
#import "StreamResolver.h"
#import "DownloadLog.h"
#import "../../Runtime/Preferences.h"

#import <objc/message.h>

NSString * const YTKACEDownloadMethodKey = @"YTKACE.Preference.Downloads.Method";

static NSString * const YTKACEDirectUserAgent =
    @"Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 "
     "(KHTML, like Gecko) Version/26.0 Safari/605.1.15";
static NSString * const YTKACEDirectVisitorKey = @"YTKACE.Cache.DirectVisitor";
static const NSTimeInterval YTKACEDirectVisitorLifetime = 7.0 * 24.0 * 60.0 * 60.0;
static const int64_t YTKACEDirectChunkSize = 8 * 1024 * 1024;
static const NSInteger YTKACEDirectChunkAttempts = 4;

static NSInteger YTKACEDownloadMethod(void) {
    id stored = YTKACEPreferenceObject(YTKACEDownloadMethodKey);
    if ([stored respondsToSelector:@selector(integerValue)]) return [stored integerValue];
    return YTKACEFeatureEnabled(@"YTKACE.Preference.Downloads.TVClient") ? 2 : 0;
}

BOOL YTKACEDirectDownloadsEnabled(void) {
    return YTKACEDownloadMethod() == 1;
}

BOOL YTKACETVDownloadsEnabled(void) {
    return YTKACEDownloadMethod() == 2;
}

@interface YTKACEDirectTask ()
@property(atomic, assign) BOOL cancelled;
@property(atomic, assign) BOOL paused;
@property(atomic, strong) NSURLSessionTask *currentTask;
@end

@implementation YTKACEDirectTask
- (void)cancel {
    self.cancelled = YES;
    [self.currentTask cancel];
}

- (void)pause {
    if (self.cancelled) return;
    self.paused = YES;
    [self.currentTask cancel];
}

- (void)resume {
    self.paused = NO;
}
@end

// Blocks the download thread while paused. NO if cancelled meanwhile.
static BOOL YTKACEDirectWaitWhilePaused(YTKACEDirectTask *task) {
    while (task.paused && !task.cancelled) [NSThread sleepForTimeInterval:0.2];
    return !task.cancelled;
}

static NSError *YTKACEDirectError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"YTKACEDirect" code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

static NSDictionary *YTKACEDirectContext(NSString *visitor) {
    NSMutableDictionary *client = [@{
        @"clientName": @"VISIONOS", @"clientVersion": @"1.02",
        @"osName": @"visionOS", @"osVersion": @"26.5.23O471",
        @"deviceMake": @"Apple", @"deviceModel": @"RealityDevice17,1",
        @"userAgent": YTKACEDirectUserAgent,
        @"hl": @"en", @"gl": @"US"} mutableCopy];
    if (visitor.length != 0) client[@"visitorData"] = visitor;
    return @{@"client": client};
}

static NSData *YTKACEDirectFetch(NSURLRequest *request, YTKACEDirectTask *task,
                                 NSInteger *status, NSError **error) {
    __block NSData *result = nil;
    __block NSInteger code = 0;
    __block NSError *failure = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSURLSessionDataTask *dataTask = [NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *taskError) {
            result = data;
            failure = taskError;
            code = [response isKindOfClass:NSHTTPURLResponse.class]
                ? ((NSHTTPURLResponse *)response).statusCode : 0;
            dispatch_semaphore_signal(done);
        }];
    task.currentTask = dataTask;
    [dataTask resume];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(90 * NSEC_PER_SEC))) != 0) {
        [dataTask cancel];
        failure = YTKACEDirectError(2, @"request timed out");
    }
    task.currentTask = nil;
    if (status != NULL) *status = code;
    if (error != NULL) *error = failure;
    return result;
}

@interface YTKACEDirectChunkReceiver : NSObject <NSURLSessionDataDelegate>
@property(nonatomic, strong) NSMutableData *data;
@property(nonatomic, assign) NSInteger status;
@property(nonatomic, strong) NSError *error;
@property(nonatomic, strong) dispatch_semaphore_t done;
@property(nonatomic, copy) void (^received)(int64_t bytes);
@property(nonatomic, assign) CFAbsoluteTime lastReport;
@end

@implementation YTKACEDirectChunkReceiver

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveResponse:(NSURLResponse *)response
     completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    (void)session;
    (void)dataTask;
    self.status = [response isKindOfClass:NSHTTPURLResponse.class]
        ? ((NSHTTPURLResponse *)response).statusCode : 0;
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
    (void)session;
    (void)dataTask;
    [self.data appendData:data];
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (self.received != nil && now - self.lastReport >= 0.1) {
        self.lastReport = now;
        self.received((int64_t)self.data.length);
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    didCompleteWithError:(NSError *)error {
    (void)session;
    (void)task;
    self.error = error;
    dispatch_semaphore_signal(self.done);
}

@end

static NSData *YTKACEDirectFetchChunk(NSURLRequest *request, YTKACEDirectTask *task,
                                      void (^received)(int64_t bytes),
                                      NSInteger *status, NSError **error) {
    YTKACEDirectChunkReceiver *receiver = [YTKACEDirectChunkReceiver new];
    receiver.data = [NSMutableData data];
    receiver.done = dispatch_semaphore_create(0);
    receiver.received = received;
    NSURLSessionDataTask *dataTask = [NSURLSession.sharedSession dataTaskWithRequest:request];
    dataTask.delegate = receiver;
    task.currentTask = dataTask;
    [dataTask resume];
    if (dispatch_semaphore_wait(receiver.done, dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(90 * NSEC_PER_SEC))) != 0) {
        [dataTask cancel];
        receiver.error = YTKACEDirectError(2, @"request timed out");
    }
    task.currentTask = nil;
    if (status != NULL) *status = receiver.status;
    if (error != NULL) *error = receiver.error;
    return receiver.error == nil ? receiver.data : nil;
}

static NSMutableURLRequest *YTKACEDirectAPIRequest(NSString *path, NSDictionary *body,
                                                   NSString *visitor) {
    NSURL *URL = [NSURL URLWithString:
        [@"https://youtubei.googleapis.com/youtubei/v1/" stringByAppendingString:path]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:URL];
    request.HTTPMethod = @"POST";
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:YTKACEDirectUserAgent forHTTPHeaderField:@"User-Agent"];
    if (visitor.length != 0) [request setValue:visitor forHTTPHeaderField:@"X-Goog-Visitor-Id"];
    return request;
}

static NSString *YTKACEDirectVisitor(BOOL refresh, YTKACEDirectTask *task) {
    NSDictionary *cached = YTKACEPreferenceObject(YTKACEDirectVisitorKey);
    if (!refresh && [cached isKindOfClass:NSDictionary.class]) {
        NSString *value = cached[@"id"];
        NSNumber *time = cached[@"time"];
        if ([value isKindOfClass:NSString.class] && value.length != 0 &&
            [time isKindOfClass:NSNumber.class] &&
            NSDate.date.timeIntervalSince1970 - time.doubleValue < YTKACEDirectVisitorLifetime) {
            return value;
        }
    }
    NSString *visitor = nil;
    for (NSInteger attempt = 0; attempt < 3 && visitor.length == 0 && !task.cancelled; attempt++) {
        if (attempt > 0) [NSThread sleepForTimeInterval:0.4];
        NSData *data = YTKACEDirectFetch(YTKACEDirectAPIRequest(
            @"guide?prettyPrint=false&fields=responseContext.visitorData",
            @{@"context": YTKACEDirectContext(nil)}, nil), task, NULL, NULL);
        id json = data.length != 0 ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        id value = [json isKindOfClass:NSDictionary.class] ? json[@"responseContext"][@"visitorData"] : nil;
        visitor = [value isKindOfClass:NSString.class] ? value : nil;
    }
    if (visitor.length == 0) return nil;
    YTKACESetPreferenceObject(YTKACEDirectVisitorKey,
        @{@"id": visitor, @"time": @(NSDate.date.timeIntervalSince1970)});
    return visitor;
}

static NSArray<YTKACEStreamOption *> *YTKACEDirectOptions(NSString *videoID, YTKACEDirectTask *task,
                                                          NSString **reason) {
    Class responseClass = NSClassFromString(@"YTIPlayerResponse");
    SEL initSelector = NSSelectorFromString(@"initWithData:error:");
    if (responseClass == Nil || ![responseClass instancesRespondToSelector:initSelector]) {
        if (reason != NULL) *reason = @"player response class unavailable";
        return @[];
    }
    for (NSInteger attempt = 0; attempt < 2 && !task.cancelled; attempt++) {
        NSString *visitor = YTKACEDirectVisitor(attempt > 0, task);
        NSDictionary *body = @{@"context": YTKACEDirectContext(visitor), @"videoId": videoID,
                               @"contentCheckOk": @YES, @"racyCheckOk": @YES};
        NSInteger status = 0;
        NSData *proto = YTKACEDirectFetch(
            YTKACEDirectAPIRequest(@"player?alt=proto", body, visitor), task, &status, NULL);
        id response = proto.length != 0
            ? ((id (*)(id, SEL, id, NSError **))objc_msgSend)(
                [responseClass alloc], initSelector, proto, NULL) : nil;
        NSMutableArray<YTKACEStreamOption *> *options = [NSMutableArray array];
        for (YTKACEStreamOption *option in [YTKACEStreamResolver optionsFromPlayerResponse:response]) {
            if (option.URL != nil && option.adaptive) [options addObject:option];
        }
        if (options.count != 0) return options;
        id playability = [response valueForKey:@"playabilityStatus"];
        if (reason != NULL) {
            *reason = [NSString stringWithFormat:@"no direct formats http=%ld reason=%@",
                (long)status, [playability valueForKey:@"reason"] ?: @"none"];
        }
    }
    return @[];
}

static NSString *YTKACEDirectCodec(YTKACEStreamOption *option) {
    NSString *mime = option.mimeType ?: @"";
    NSRange codecs = [mime rangeOfString:@"codecs=\""];
    if (codecs.location == NSNotFound) return mime;
    NSString *rest = [mime substringFromIndex:NSMaxRange(codecs)];
    NSRange dot = [rest rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@".\""]];
    NSString *family = dot.location == NSNotFound ? rest : [rest substringToIndex:dot.location];
    NSString *container = [mime componentsSeparatedByString:@";"].firstObject ?: @"";
    return [NSString stringWithFormat:@"%@|%@", container, family];
}

static YTKACEStreamOption *YTKACEDirectMatch(NSArray<YTKACEStreamOption *> *options,
                                             YTKACEStreamOption *wanted, BOOL audio) {
    NSMutableArray<YTKACEStreamOption *> *pool = [NSMutableArray array];
    for (YTKACEStreamOption *option in options) {
        if (option.audioOnly == audio) [pool addObject:option];
    }
    if (pool.count == 0) return nil;
    // Audio fallbacks take the best bitrate, not whatever is listed first.
    if (audio) [pool sortUsingComparator:^NSComparisonResult(YTKACEStreamOption *a, YTKACEStreamOption *b) {
        return a.bitrate == b.bitrate ? NSOrderedSame : (a.bitrate > b.bitrate ? NSOrderedAscending : NSOrderedDescending);
    }];
    if (wanted == nil) return pool.firstObject;
    BOOL wantsTrack = audio && wanted.audioTrackID.length != 0;
    for (YTKACEStreamOption *option in pool) {
        if (option.itag == wanted.itag &&
            (!wantsTrack || [option.audioTrackID isEqualToString:wanted.audioTrackID])) {
            return option;
        }
    }
    for (YTKACEStreamOption *option in pool) {
        if (option.itag == wanted.itag) return option;
    }
    NSString *codec = YTKACEDirectCodec(wanted);
    for (YTKACEStreamOption *option in pool) {
        if (![YTKACEDirectCodec(option) isEqualToString:codec]) continue;
        if (audio) {
            if (!wantsTrack || [option.audioTrackID isEqualToString:wanted.audioTrackID]) return option;
        } else if (option.height == wanted.height) {
            return option;
        }
    }
    return nil;
}

@interface YTKACEDirectJob : NSObject
@property(nonatomic, copy) NSString *videoID;
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, strong) YTKACEDirectTask *task;
@property(nonatomic, copy) NSArray<YTKACEStreamOption *> *options;
@end

@implementation YTKACEDirectJob

- (BOOL)refreshOptions {
    NSString *reason = nil;
    NSArray *options = YTKACEDirectOptions(self.videoID, self.task, &reason);
    if (options.count == 0) {
        YTKACEDownloadLog(self.identifier, @"direct refresh failed %@", reason ?: @"");
        return NO;
    }
    self.options = options;
    return YES;
}

- (BOOL)downloadOption:(YTKACEStreamOption *)option
                 audio:(BOOL)audio
                toFile:(NSURL *)file
              progress:(void (^)(int64_t bytes))progress
                 error:(NSError **)error {
    [NSFileManager.defaultManager createFileAtPath:file.path contents:nil attributes:nil];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingToURL:file error:error];
    if (handle == nil) return NO;
    YTKACEStreamOption *current = option;
    int64_t total = MAX((int64_t)current.contentLength, 0);
    int64_t offset = 0;
    BOOL finished = NO;
    while (!finished) {
        YTKACEDirectWaitWhilePaused(self.task);
        if (self.task.cancelled) {
            [handle closeFile];
            if (error != NULL) *error = [NSError errorWithDomain:NSURLErrorDomain
                code:NSURLErrorCancelled userInfo:nil];
            return NO;
        }
        int64_t end = total > 0 ? MIN(offset + YTKACEDirectChunkSize, total) - 1
                                : offset + YTKACEDirectChunkSize - 1;
        NSData *chunk = nil;
        NSInteger status = 0;
        for (NSInteger attempt = 0; attempt < YTKACEDirectChunkAttempts && chunk == nil; attempt++) {
            if (self.task.cancelled) break;
            if (attempt > 0) [NSThread sleepForTimeInterval:0.6 * attempt];
            NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:current.URL];
            [request setValue:[NSString stringWithFormat:@"bytes=%lld-%lld", offset, end]
                forHTTPHeaderField:@"Range"];
            [request setValue:YTKACEDirectUserAgent forHTTPHeaderField:@"User-Agent"];
            request.timeoutInterval = 45.0;
            NSError *fetchError = nil;
            int64_t chunkStart = offset;
            NSData *data = YTKACEDirectFetchChunk(request, self.task, ^(int64_t bytes) {
                if (progress != nil) progress(chunkStart + bytes);
            }, &status, &fetchError);
            BOOL ok = (status == 206 || status == 200) && data.length != 0 &&
                (total <= 0 || (int64_t)data.length == end - offset + 1);
            if (ok) {
                chunk = data;
                break;
            }
            if (self.task.paused && !self.task.cancelled) {
                // Pause dropped this chunk; fetch it again once resumed, without using up a retry.
                YTKACEDownloadLog(self.identifier, @"direct paused itag=%ld offset=%lld", (long)current.itag, offset);
                if (!YTKACEDirectWaitWhilePaused(self.task)) break;
                YTKACEDownloadLog(self.identifier, @"direct resumed itag=%ld offset=%lld", (long)current.itag, offset);
                attempt -= 1;
                continue;
            }
            YTKACEDownloadLog(self.identifier, @"direct chunk retry itag=%ld offset=%lld http=%ld error=%@",
                (long)current.itag, offset, (long)status, fetchError.localizedDescription ?: @"none");
            if ((status == 403 || status == 410 || attempt == 1) && [self refreshOptions]) {
                YTKACEStreamOption *renewed = YTKACEDirectMatch(self.options, current, audio);
                if (renewed != nil) current = renewed;
            }
        }
        if (chunk == nil) {
            [handle closeFile];
            if (error != NULL) {
                *error = self.task.cancelled
                    ? [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil]
                    : YTKACEDirectError(3, [NSString stringWithFormat:
                        @"chunk failed at %lld http=%ld", offset, (long)status]);
            }
            return NO;
        }
        [handle writeData:chunk];
        offset += (int64_t)chunk.length;
        if (progress != nil) progress(offset);
        finished = total > 0 ? offset >= total : (int64_t)chunk.length < YTKACEDirectChunkSize;
    }
    [handle closeFile];
    return YES;
}

@end

@implementation YTKACEDirectDownloader

+ (void)fetchOptionsForVideoID:(NSString *)videoID
                    completion:(void (^)(NSArray<YTKACEStreamOption *> *options))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *reason = nil;
        NSArray *options = videoID.length == 0 ? @[] :
            YTKACEDirectOptions(videoID, [YTKACEDirectTask new], &reason);
        YTKACEDownloadLog(@"direct", @"formats video=%@ count=%lu %@", videoID,
            (unsigned long)options.count, reason ?: @"");
        dispatch_async(dispatch_get_main_queue(), ^{ completion(options); });
    });
}

+ (NSString *)codecNameForOption:(YTKACEStreamOption *)option {
    NSString *mime = option.mimeType.lowercaseString ?: @"";
    if ([mime containsString:@"avc1"]) return @"H.264";
    if ([mime containsString:@"av01"]) return @"AV1";
    if ([mime containsString:@"vp9"] || [mime containsString:@"vp09"]) return @"VP9";
    if ([mime containsString:@"opus"]) return @"Opus";
    if ([mime containsString:@"mp4a"]) return @"AAC";
    return [mime componentsSeparatedByString:@";"].firstObject ?: @"";
}

+ (YTKACEDirectTask *)downloadVideoID:(NSString *)videoID
                          videoOption:(YTKACEStreamOption *)videoOption
                          audioOption:(YTKACEStreamOption *)audioOption
                            audioOnly:(BOOL)audioOnly
                           identifier:(NSString *)identifier
                             progress:(YTKACESABRProgress)progress
                           completion:(YTKACESABRCompletion)completion {
    YTKACEDirectTask *task = [YTKACEDirectTask new];
    YTKACEDirectJob *job = [YTKACEDirectJob new];
    job.videoID = videoID;
    job.identifier = identifier;
    job.task = task;
    void (^finish)(NSURL *, NSURL *, NSError *) = ^(NSURL *video, NSURL *audio, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(video, audio, error); });
    };
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (videoID.length == 0) {
            finish(nil, nil, YTKACEDirectError(1, @"missing video id"));
            return;
        }
        if (![job refreshOptions]) {
            finish(nil, nil, YTKACEDirectError(1, @"no direct formats"));
            return;
        }
        YTKACEStreamOption *video = audioOnly ? nil : YTKACEDirectMatch(job.options, videoOption, NO);
        YTKACEStreamOption *audio = YTKACEDirectMatch(job.options, audioOption, YES);
        if (audio == nil || (!audioOnly && video == nil)) {
            finish(nil, nil, YTKACEDirectError(4, @"selected format not offered directly"));
            return;
        }
        YTKACEDownloadLog(identifier, @"direct start video=%ld audio=%ld wanted=%ld offered=%@",
            (long)video.itag, (long)audio.itag, (long)audioOption.itag,
            [[job.options valueForKey:@"itag"] componentsJoinedByString:@","]);
        NSURL *directory = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
            URLByAppendingPathComponent:[NSString stringWithFormat:@"YTKACE-%@",
                NSUUID.UUID.UUIDString] isDirectory:YES];
        [NSFileManager.defaultManager createDirectoryAtURL:directory
            withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *(^extension)(YTKACEStreamOption *) = ^NSString *(YTKACEStreamOption *option) {
            return [option.mimeType containsString:@"webm"] ? @"webm" :
                ([option.mimeType hasPrefix:@"audio/"] ? @"m4a" : @"mp4");
        };
        NSURL *videoURL = video == nil ? nil : [directory URLByAppendingPathComponent:
            [@"video." stringByAppendingString:extension(video)]];
        NSURL *audioURL = [directory URLByAppendingPathComponent:
            [@"audio." stringByAppendingString:extension(audio)]];
        __block int64_t videoBytes = 0;
        __block int64_t audioBytes = 0;
        int64_t videoTotal = MAX((int64_t)video.contentLength, 1);
        int64_t audioTotal = MAX((int64_t)audio.contentLength, 1);
        void (^report)(NSInteger) = ^(NSInteger phase) {
            if (progress == nil) return;
            double audioProgress = MIN(1.0, (double)audioBytes / (double)audioTotal);
            double videoProgress = MIN(1.0, (double)videoBytes / (double)videoTotal);
            int64_t a = audioBytes, v = videoBytes;
            dispatch_async(dispatch_get_main_queue(), ^{
                progress(audioProgress, videoProgress, a, v, phase);
            });
        };
        NSError *error = nil;
        if (video != nil && ![job downloadOption:video audio:NO toFile:videoURL
                progress:^(int64_t bytes) { videoBytes = bytes; report(0); } error:&error]) {
            [NSFileManager.defaultManager removeItemAtURL:directory error:nil];
            YTKACEDownloadLog(identifier, @"direct video failed %@", error.localizedDescription);
            finish(nil, nil, error);
            return;
        }
        if (![job downloadOption:audio audio:YES toFile:audioURL
                progress:^(int64_t bytes) { audioBytes = bytes; report(1); } error:&error]) {
            [NSFileManager.defaultManager removeItemAtURL:directory error:nil];
            YTKACEDownloadLog(identifier, @"direct audio failed %@", error.localizedDescription);
            finish(nil, nil, error);
            return;
        }
        YTKACEDownloadLog(identifier, @"direct complete video=%lld audio=%lld",
            videoBytes, audioBytes);
        finish(videoURL, audioURL, nil);
    });
    return task;
}

@end
