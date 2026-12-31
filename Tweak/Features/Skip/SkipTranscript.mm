#import "SkipTranscript.h"
#import "SkipCore.h"

#import <objc/message.h>

static NSString * const YTKACESkipPublicInnerTubeKey =
    @"AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8";
static NSString * const YTKACESkipAndroidClientVersion = @"20.10.38";
static NSString * const YTKACESkipDefaultWebClientVersion = @"2.20261023.01.00";
static NSString * const YTKACESkipPanelID = @"PAmodern_transcript_view";
static const double YTKACESkipPanelStartOffset = 0.5;
static const NSTimeInterval YTKACESkipFetchTimeout = 20.0;
static const NSTimeInterval YTKACESkipTranscriptCacheLifetime = 5.0 * 60.0;
static const NSUInteger YTKACESkipTranscriptCacheLimit = 40;
static const NSInteger YTKACESkipTranscriptAttempts = 3;
static const NSTimeInterval YTKACESkipRetryDelay = 2.0;

static NSMutableDictionary<NSString *, NSDictionary *> *YTKACESkipTranscriptCache;
static NSMutableArray<NSString *> *YTKACESkipTranscriptCacheOrder;

#pragma mark - Helpers

static id YTKACESkipMessage(id receiver, NSArray<NSString *> *names) {
    if (receiver == nil) return nil;
    if ([receiver isKindOfClass:NSDictionary.class]) {
        for (NSString *name in names) {
            id value = ((NSDictionary *)receiver)[name];
            if (value != nil && ![value isKindOfClass:NSNull.class]) return value;
        }
        return nil;
    }
    for (NSString *name in names) {
        SEL selector = NSSelectorFromString(name);
        if ([receiver respondsToSelector:selector]) {
            id value = ((id (*)(id, SEL))objc_msgSend)(receiver, selector);
            if (value != nil) return value;
        }
    }
    return nil;
}

static NSString *YTKACESkipURLStringFromValue(id value) {
    if (value == nil) return nil;
    if ([value isKindOfClass:NSURL.class]) return ((NSURL *)value).absoluteString;
    if ([value isKindOfClass:NSString.class]) return (NSString *)value;
    id nested = YTKACESkipMessage(value, @[@"baseUrl", @"baseURL", @"URL", @"url"]);
    if (nested != nil && nested != value) return YTKACESkipURLStringFromValue(nested);
    return nil;
}

static BOOL YTKACESkipHasPOProtection(NSString *URLString) {
    if (![URLString isKindOfClass:NSString.class] || URLString.length == 0) return NO;
    NSRange range = [URLString rangeOfString:@"exp=xpe"];
    if (range.location == NSNotFound) return NO;
    const BOOL prefixOK = range.location > 0 &&
        ([URLString characterAtIndex:range.location - 1] == '?' ||
         [URLString characterAtIndex:range.location - 1] == '&');
    const NSUInteger end = NSMaxRange(range);
    const BOOL suffixOK = end == URLString.length ||
        [URLString characterAtIndex:end] == '&';
    return prefixOK && suffixOK;
}

static NSURL *YTKACESkipStripFormat(NSURL *URL) {
    if (URL == nil) return nil;
    NSURLComponents *components =
        [NSURLComponents componentsWithURL:URL resolvingAgainstBaseURL:NO];
    if (components == nil) return URL;
    NSMutableArray<NSURLQueryItem *> *items = [NSMutableArray array];
    for (NSURLQueryItem *item in components.queryItems) {
        if (![item.name isEqualToString:@"fmt"]) [items addObject:item];
    }
    components.queryItems = items.count != 0 ? items : nil;
    return components.URL ?: URL;
}

static BOOL YTKACESkipIsHungarianCode(NSString *code) {
    if (![code isKindOfClass:NSString.class]) return NO;
    NSString *lower = code.lowercaseString;
    return [lower isEqualToString:@"hu"] || [lower hasPrefix:@"hu-"];
}

static id YTKACESkipChooseHungarianTrack(id tracks) {
    if (![tracks isKindOfClass:NSArray.class] || [(NSArray *)tracks count] == 0) return nil;
    NSMutableArray *hungarian = [NSMutableArray array];
    for (id track in (NSArray *)tracks) {
        if (track == nil || [track isKindOfClass:NSNull.class]) continue;
        id code = YTKACESkipMessage(track, @[@"languageCode"]);
        if ([code isKindOfClass:NSString.class] && YTKACESkipIsHungarianCode(code)) {
            [hungarian addObject:track];
        }
    }
    if (hungarian.count == 0) return nil;
    for (id track in hungarian) {
        id kind = YTKACESkipMessage(track, @[@"kind"]);
        if (![kind isKindOfClass:NSString.class] || ![kind isEqualToString:@"asr"]) {
            return track;
        }
    }
    for (id track in hungarian) {
        id kind = YTKACESkipMessage(track, @[@"kind"]);
        id code = YTKACESkipMessage(track, @[@"languageCode"]);
        if ([kind isKindOfClass:NSString.class] && [kind isEqualToString:@"asr"] &&
            [code isKindOfClass:NSString.class] && [code isEqualToString:@"hu"]) {
            return track;
        }
    }
    return hungarian.firstObject;
}

static id YTKACESkipActiveTracks(id controller) {
    if (controller == nil) return nil;
    id video = YTKACESkipMessage(controller, @[@"activeVideo"]);
    NSArray<NSString *> *names = @[@"availableCaptionTracks", @"captionTracks",
                                   @"captionTracksArray"];
    id tracks = YTKACESkipMessage(video, names);
    if (![tracks isKindOfClass:NSArray.class] || [(NSArray *)tracks count] == 0) {
        tracks = YTKACESkipMessage(controller, names);
    }
    return [tracks isKindOfClass:NSArray.class] ? tracks : nil;
}

#pragma mark - Cache

static NSDictionary *YTKACESkipGetCachedTranscript(NSString *videoID) {
    if (videoID.length == 0) return nil;
    if (YTKACESkipTranscriptCache == nil) {
        YTKACESkipTranscriptCache = [NSMutableDictionary dictionary];
        YTKACESkipTranscriptCacheOrder = [NSMutableArray array];
    }
    NSDictionary *entry = YTKACESkipTranscriptCache[videoID];
    if (entry == nil) return nil;
    const NSTimeInterval storedAt = [entry[@"storedAt"] doubleValue];
    if (NSDate.date.timeIntervalSince1970 - storedAt > YTKACESkipTranscriptCacheLifetime) {
        [YTKACESkipTranscriptCache removeObjectForKey:videoID];
        [YTKACESkipTranscriptCacheOrder removeObject:videoID];
        return nil;
    }
    return entry[@"result"];
}

static void YTKACESkipStoreCachedTranscript(NSString *videoID, NSDictionary *result) {
    if (videoID.length == 0 || result == nil) return;
    if (YTKACESkipTranscriptCache == nil) {
        YTKACESkipTranscriptCache = [NSMutableDictionary dictionary];
        YTKACESkipTranscriptCacheOrder = [NSMutableArray array];
    }
    YTKACESkipTranscriptCache[videoID] = @{
        @"storedAt": @(NSDate.date.timeIntervalSince1970),
        @"result": result
    };
    [YTKACESkipTranscriptCacheOrder removeObject:videoID];
    [YTKACESkipTranscriptCacheOrder addObject:videoID];
    while (YTKACESkipTranscriptCacheOrder.count > YTKACESkipTranscriptCacheLimit) {
        NSString *oldest = YTKACESkipTranscriptCacheOrder.firstObject;
        if (oldest == nil) break;
        [YTKACESkipTranscriptCacheOrder removeObjectAtIndex:0];
        [YTKACESkipTranscriptCache removeObjectForKey:oldest];
    }
}

#pragma mark - Timed text

static void YTKACESkipFetchTimedText(NSString *rawURL,
                                     void (^done)(NSArray * _Nullable cues,
                                                  NSString * _Nullable errorCode)) {
    if (![rawURL isKindOfClass:NSString.class] || rawURL.length == 0) {
        done(nil, @"fetch-error");
        return;
    }
    if (YTKACESkipHasPOProtection(rawURL)) {
        done(nil, @"pot-required");
        return;
    }
    NSURL *URL = [NSURL URLWithString:rawURL];
    if (URL == nil) {
        done(nil, @"fetch-error");
        return;
    }
    URL = YTKACESkipStripFormat(URL);
    NSMutableURLRequest *request =
        [NSMutableURLRequest requestWithURL:URL
                                cachePolicy:NSURLRequestReloadIgnoringLocalAndRemoteCacheData
                            timeoutInterval:YTKACESkipFetchTimeout];
    request.HTTPMethod = @"GET";
    [request setValue:@"text/xml,application/xml,text/plain,*/*"
   forHTTPHeaderField:@"Accept"];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        const NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
            ? [(NSHTTPURLResponse *)response statusCode] : 0;
        NSArray *cues = nil;
        NSString *code = nil;
        if (error != nil || status < 200 || status >= 300) {
            code = @"fetch-error";
        } else {
            NSString *text = data.length != 0
                ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
            if (text == nil && data.length != 0) {
                text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
            }
            NSString *trimmed = [text stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (trimmed.length == 0) {
                code = @"empty-captions";
            } else {
                cues = YTKACESkipParseTimedText(text);
                if (cues.count == 0) code = @"parse-error";
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            done(cues.count != 0 ? cues : nil, code);
        });
    }] resume];
}

#pragma mark - InnerTube player (captions fallback)

static void YTKACESkipRequestPlayer(NSString *videoID,
                                    void (^done)(NSDictionary * _Nullable response,
                                                 NSString * _Nullable errorCode)) {
    NSString *URLString = [NSString stringWithFormat:
        @"https://www.youtube.com/youtubei/v1/player?key=%@&prettyPrint=false",
        YTKACESkipPublicInnerTubeKey];
    NSURL *URL = [NSURL URLWithString:URLString];
    if (URL == nil) {
        done(nil, @"api-error");
        return;
    }
    NSDictionary *body = @{
        @"context": @{
            @"client": @{
                @"clientName": @"ANDROID",
                @"clientVersion": YTKACESkipAndroidClientVersion,
                @"androidSdkVersion": @30,
                @"hl": @"hu",
                @"gl": @"HU"
            }
        },
        @"videoId": videoID,
        @"contentCheckOk": @YES,
        @"racyCheckOk": @YES
    };
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
    if (bodyData == nil) {
        done(nil, @"api-error");
        return;
    }
    NSMutableURLRequest *request =
        [NSMutableURLRequest requestWithURL:URL
                                cachePolicy:NSURLRequestReloadIgnoringLocalAndRemoteCacheData
                            timeoutInterval:YTKACESkipFetchTimeout];
    request.HTTPMethod = @"POST";
    request.HTTPBody = bodyData;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [request setValue:@"3" forHTTPHeaderField:@"X-YouTube-Client-Name"];
    [request setValue:YTKACESkipAndroidClientVersion
   forHTTPHeaderField:@"X-YouTube-Client-Version"];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        const NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
            ? [(NSHTTPURLResponse *)response statusCode] : 0;
        NSDictionary *json = nil;
        NSString *code = nil;
        if (error != nil || status < 200 || status >= 300 || data.length == 0) {
            code = @"api-error";
        } else {
            id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            if (![parsed isKindOfClass:NSDictionary.class]) {
                code = @"api-error";
            } else {
                json = parsed;
                id playability = json[@"playabilityStatus"];
                id playabilityStatus = [playability isKindOfClass:NSDictionary.class]
                    ? ((NSDictionary *)playability)[@"status"] : nil;
                if ([playabilityStatus isKindOfClass:NSString.class] &&
                    ![playabilityStatus isEqualToString:@"OK"]) {
                    code = @"api-error";
                    json = nil;
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            done(json, code);
        });
    }] resume];
}

#pragma mark - Transcript panel (get_panel fallback)

static NSString *YTKACESkipPanelParams(NSString *videoID) {
    static const unsigned char prefix[5] = {0xaa, 0x09, 0x0f, 0x0a, 0x0b};
    static const unsigned char suffix[2] = {0x18, 0x01};
    NSMutableData *data = [NSMutableData dataWithBytes:prefix length:sizeof(prefix)];
    NSData *identifier = [videoID dataUsingEncoding:NSUTF8StringEncoding];
    if (identifier != nil) [data appendData:identifier];
    [data appendBytes:suffix length:sizeof(suffix)];
    return [data base64EncodedStringWithOptions:0];
}

static void YTKACESkipFetchPanel(NSString *videoID,
                                 void (^done)(NSArray * _Nullable cues,
                                              NSString * _Nullable errorCode)) {
    NSString *URLString = [NSString stringWithFormat:
        @"https://www.youtube.com/youtubei/v1/get_panel?key=%@&prettyPrint=false",
        YTKACESkipPublicInnerTubeKey];
    NSURL *URL = [NSURL URLWithString:URLString];
    if (URL == nil) {
        done(nil, @"panel-error");
        return;
    }
    NSDictionary *body = @{
        @"context": @{
            @"client": @{
                @"clientName": @"WEB",
                @"clientVersion": YTKACESkipDefaultWebClientVersion,
                @"hl": @"hu",
                @"gl": @"HU"
            }
        },
        @"panelId": YTKACESkipPanelID,
        @"params": YTKACESkipPanelParams(videoID)
    };
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
    if (bodyData == nil) {
        done(nil, @"panel-error");
        return;
    }
    NSMutableURLRequest *request =
        [NSMutableURLRequest requestWithURL:URL
                                cachePolicy:NSURLRequestReloadIgnoringLocalAndRemoteCacheData
                            timeoutInterval:YTKACESkipFetchTimeout];
    request.HTTPMethod = @"POST";
    request.HTTPBody = bodyData;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [request setValue:@"1" forHTTPHeaderField:@"X-YouTube-Client-Name"];
    [request setValue:YTKACESkipDefaultWebClientVersion
   forHTTPHeaderField:@"X-YouTube-Client-Version"];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        const NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
            ? [(NSHTTPURLResponse *)response statusCode] : 0;
        NSArray *cues = nil;
        NSString *code = nil;
        if (error != nil || status < 200 || status >= 300 || data.length == 0) {
            code = @"panel-error";
        } else {
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
            cues = YTKACESkipParsePanelTranscript(json, YTKACESkipPanelStartOffset);
            if (cues.count == 0) code = @"parse-error";
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            done(cues.count != 0 ? cues : nil, code);
        });
    }] resume];
}

#pragma mark - Attempt flow

static void YTKACESkipTranscriptSecondStage(NSString *videoID,
                                            NSString *priorErrorCode,
                                            void (^done)(NSDictionary *result)) {
    YTKACESkipRequestPlayer(videoID, ^(NSDictionary *playerData, NSString *playerError) {
        NSString *title = nil;
        id details = [playerData isKindOfClass:NSDictionary.class]
            ? playerData[@"videoDetails"] : nil;
        if ([details isKindOfClass:NSDictionary.class]) {
            id value = ((NSDictionary *)details)[@"title"];
            if ([value isKindOfClass:NSString.class]) title = value;
        }
        NSArray *tracks = nil;
        id captions = [playerData isKindOfClass:NSDictionary.class]
            ? playerData[@"captions"] : nil;
        if ([captions isKindOfClass:NSDictionary.class]) {
            id tracklist = ((NSDictionary *)captions)[@"playerCaptionsTracklistRenderer"];
            if (![tracklist isKindOfClass:NSDictionary.class]) {
                tracklist = ((NSDictionary *)captions)[@"playerCaptionsTrackListRenderer"];
            }
            if ([tracklist isKindOfClass:NSDictionary.class]) {
                id candidate = ((NSDictionary *)tracklist)[@"captionTracks"];
                if (![candidate isKindOfClass:NSArray.class]) {
                    candidate = ((NSDictionary *)tracklist)[@"captionTracksArray"];
                }
                if ([candidate isKindOfClass:NSArray.class]) tracks = candidate;
            }
        }
        id track = YTKACESkipChooseHungarianTrack(tracks);

        void (^afterTimedText)(NSString *) = ^(NSString *timedTextCode) {
            YTKACESkipFetchPanel(videoID, ^(NSArray *cues, NSString *panelCode) {
                if (cues.count != 0) {
                    NSMutableDictionary *result = [@{
                        @"ok": @YES,
                        @"source": @"panel",
                        @"cues": cues
                    } mutableCopy];
                    if (title.length != 0) result[@"title"] = title;
                    done(result);
                    return;
                }
                const BOOL potRequired =
                    [timedTextCode isEqualToString:@"pot-required"] ||
                    [panelCode isEqualToString:@"pot-required"];
                NSString *code = potRequired ? @"pot-required"
                    : ([panelCode isEqualToString:@"parse-error"] ? @"parse-error"
                                                                   : @"fetch-error");
                done(@{@"ok": @NO, @"code": code});
            });
        };

        if (track != nil) {
            NSString *URLString = YTKACESkipURLStringFromValue(
                YTKACESkipMessage(track, @[@"baseUrl", @"baseURL", @"URL", @"url"]));
            if (URLString.length != 0) {
                YTKACESkipFetchTimedText(URLString, ^(NSArray *cues, NSString *code) {
                    if (cues.count != 0) {
                        NSMutableDictionary *result = [@{
                            @"ok": @YES,
                            @"source": @"timedtext",
                            @"cues": cues
                        } mutableCopy];
                        if (title.length != 0) result[@"title"] = title;
                        done(result);
                        return;
                    }
                    afterTimedText(code ?: priorErrorCode ?: playerError);
                });
                return;
            }
        }
        afterTimedText(priorErrorCode ?: playerError);
    });
}

static void YTKACESkipTranscriptAttempt(NSString *videoID,
                                        id controller,
                                        void (^done)(NSDictionary *result)) {
    id activeTrack = YTKACESkipChooseHungarianTrack(YTKACESkipActiveTracks(controller));
    if (activeTrack != nil) {
        NSString *URLString = YTKACESkipURLStringFromValue(
            YTKACESkipMessage(activeTrack, @[@"baseUrl", @"baseURL", @"URL", @"url"]));
        if (URLString.length != 0) {
            YTKACESkipFetchTimedText(URLString, ^(NSArray *cues, NSString *code) {
                if (cues.count != 0) {
                    done(@{@"ok": @YES, @"source": @"timedtext", @"cues": cues});
                    return;
                }
                YTKACESkipTranscriptSecondStage(videoID, code, done);
            });
            return;
        }
    }
    YTKACESkipTranscriptSecondStage(videoID, nil, done);
}

static BOOL YTKACESkipIsRetryableError(NSString *code) {
    static NSSet<NSString *> *retryable;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        retryable = [NSSet setWithArray:@[
            @"api-error", @"fetch-error", @"internal-error",
            @"empty-captions", @"panel-error"
        ]];
    });
    return code.length != 0 && [retryable containsObject:code];
}

static void YTKACESkipRunTranscriptAttempt(NSString *videoID,
                                           id controller,
                                           NSInteger attempt,
                                           void (^done)(NSDictionary *result)) {
    __weak id weakController = controller;
    YTKACESkipTranscriptAttempt(videoID, controller, ^(NSDictionary *result) {
        if ([result[@"ok"] boolValue]) {
            YTKACESkipStoreCachedTranscript(videoID, result);
            done(result);
            return;
        }
        NSString *code = result[@"code"];
        if (attempt >= YTKACESkipTranscriptAttempts || !YTKACESkipIsRetryableError(code)) {
            done(result);
            return;
        }
        __weak id retainedController = weakController;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(attempt * YTKACESkipRetryDelay * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
            YTKACESkipRunTranscriptAttempt(videoID, retainedController, attempt + 1, done);
        });
    });
}

void YTKACESkipFetchTranscript(NSString *videoID,
                               id controller,
                               YTKACESkipTranscriptCompletion completion) {
    if (completion == nil) return;
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACESkipFetchTranscript(videoID, controller, completion);
        });
        return;
    }
    if (![videoID isKindOfClass:NSString.class] || videoID.length == 0) {
        completion(@{@"ok": @NO, @"code": @"bad-video-id"});
        return;
    }
    NSDictionary *cached = YTKACESkipGetCachedTranscript(videoID);
    if (cached != nil) {
        completion(cached);
        return;
    }
    YTKACESkipRunTranscriptAttempt(videoID, controller, 1, completion);
}
