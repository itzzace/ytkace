#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"
#import "../../Runtime/Localization.h"

#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>

// TV Streams: play videos from the TV client's stream. The player response gets the TV
// client's streaming data, and the player's stream requests are sent as the TV client.

static IMP YTKACETVOrigInitFull;
static IMP YTKACETVOrigInitShort;
static IMP YTKACETVOrigInitRental;

// Per stream (its URL's id= value): the visitor ID and user agent its TV response was fetched with.
static NSMutableDictionary<NSString *, NSDictionary *> *YTKACETVIdentities;
static NSDictionary *YTKACETVLastIdentity;

static NSString *YTKACETVStreamKey(NSURL *URL) {
    for (NSURLQueryItem *item in [NSURLComponents componentsWithURL:URL resolvingAgainstBaseURL:NO].queryItems) {
        if ([item.name isEqualToString:@"id"]) return item.value;
    }
    return nil;
}

BOOL YTKACETVPlaybackEnabled(void) {
    // Playback Fix > TV Streams; one Playback Fix mode at a time, so never alongside HLS.
    return YTKACEPlaybackFixMode() == 3;
}

static id YTKACETVGet(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (object == nil || ![object respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static BOOL YTKACETVSet(id object, NSString *name, id value) {
    SEL selector = NSSelectorFromString(name);
    if (object == nil || ![object respondsToSelector:selector]) return NO;
    ((void (*)(id, SEL, id))objc_msgSend)(object, selector, value);
    return YES;
}

// How long opening a video may wait for the TV data before playing the normal stream instead. The
// app is frozen meanwhile, so this stays short: the fetch starts early instead.
static const double YTKACETVWaitLimit = 1.5;
// A fetch that YouTube's bot check sends through its retries takes longer: give it this much in all.
static const double YTKACETVRetryWaitLimit = 3.0;
static const double YTKACETVRescueWaitLimit = 5.0;
// A held video only shows its loading spinner, so it can wait longer than a frozen app.
static const double YTKACETVHoldLimit = 4.0;
static const double YTKACETVHoldRetryLimit = 7.0;

@interface YTKACETVEntry : NSObject
@property(nonatomic, strong) dispatch_group_t group;
@property(nonatomic, strong) id response;
@property(nonatomic, copy) NSString *visitor;
@property(nonatomic, copy) NSString *failure;
@property(nonatomic) CFAbsoluteTime started;
@property(nonatomic) double fetchMs;
@end
@implementation YTKACETVEntry
@end

static NSMutableDictionary<NSString *, YTKACETVEntry *> *YTKACETVEntries;

// The last video switched to the TV stream, and when: for the player error log.
static NSString *YTKACETVLastVideo;
static CFAbsoluteTime YTKACETVLastSwap;

NSString *YTKACETVLastSwappedVideo(double *secondsAgo) {
    if (YTKACETVLastVideo == nil) return nil;
    if (secondsAgo != NULL) *secondsAgo = CFAbsoluteTimeGetCurrent() - YTKACETVLastSwap;
    return YTKACETVLastVideo;
}

void YTKACETVPrefetch(NSString *videoID) {
    if (!YTKACETVPlaybackEnabled() || videoID.length == 0 || YTKACETVEntries == nil) return;
    YTKACETVEntry *entry = [YTKACETVEntry new];
    @synchronized (YTKACETVEntries) {
        YTKACETVEntry *existing = YTKACETVEntries[videoID];
        // Stream URLs last hours, but keep it fresh: refetch after 10 minutes or a failure.
        if (existing != nil && existing.failure == nil && CFAbsoluteTimeGetCurrent() - existing.started < 600.0) return;
        if (YTKACETVEntries.count > 30) [YTKACETVEntries removeAllObjects];
        entry.group = dispatch_group_create();
        entry.started = CFAbsoluteTimeGetCurrent();
        YTKACETVEntries[videoID] = entry;
    }
    dispatch_group_enter(entry.group);
    YTKACETVFetchPlayerResponse(videoID, ^(id response, NSString *visitor, NSError *error) {
        entry.response = response;
        entry.visitor = visitor;
        entry.failure = response == nil ? (error.localizedDescription ?: @"no response") : nil;
        entry.fetchMs = (CFAbsoluteTimeGetCurrent() - entry.started) * 1000.0;
        dispatch_group_leave(entry.group);
    });
}

// Videos whose playback request can hold its answer until the TV stream is here. Main thread only.
static NSCountedSet<NSString *> *YTKACETVHoldable;
static const void *YTKACETVHeldKey = &YTKACETVHeldKey;
static const void *YTKACETVCancelledKey = &YTKACETVCancelledKey;
static const void *YTKACETVRebuildKey = &YTKACETVRebuildKey;

// YouTube's response object copies the stream settings when it's made, so a held one is made again
// once the TV stream is in.
static void YTKACETVSaveRebuild(id data, id (^rebuild)(void)) {
    if (objc_getAssociatedObject(data, YTKACETVHeldKey) == nil) return;
    objc_setAssociatedObject(data, YTKACETVRebuildKey, rebuild, OBJC_ASSOCIATION_COPY);
}

static id YTKACETVRebuiltPlaybackData(id playbackData, id (^rebuild)(void)) {
    SEL maker = NSSelectorFromString(@"initWithPlayerResponse:CPN:");
    id response = rebuild != nil ? rebuild() : nil;
    if (response == nil || ![playbackData respondsToSelector:maker]) return nil;
    return ((id (*)(id, SEL, id, id))objc_msgSend)([[playbackData class] alloc], maker, response,
                                                   YTKACETVGet(playbackData, @"CPN"));
}

static BOOL YTKACETVIsRefused(id data) {
    NSString *server = YTKACETVGet(YTKACETVGet(data, @"streamingData"), @"serverAbrStreamingURL");
    id playability = YTKACETVGet(data, @"playabilityStatus");
    SEL statusGetter = NSSelectorFromString(@"status");
    const int status = [playability respondsToSelector:statusGetter]
        ? ((int (*)(id, SEL))objc_msgSend)(playability, statusGetter) : -1;
    // Playability status 0 is OK in this YouTube version (a normal playable video logs 0).
    return ![server isKindOfClass:NSString.class] || server.length == 0 || status != 0;
}

static BOOL YTKACETVApply(id data, NSString *videoID, YTKACETVEntry *entry, BOOL refused, BOOL timedOut,
                          double ms, BOOL held);

static void YTKACETVSwap(id data) {
    if (!YTKACETVPlaybackEnabled() || data == nil) return;
    NSString *videoID = YTKACETVGet(YTKACETVGet(data, @"videoDetails"), @"videoId");
    if (![videoID isKindOfClass:NSString.class] || videoID.length == 0) return;
    NSString *server = YTKACETVGet(YTKACETVGet(data, @"streamingData"), @"serverAbrStreamingURL");
    if ([server isKindOfClass:NSString.class] && [server containsString:@"c=TVHTML5"]) return;
    // YouTube refused this one (no stream, or not playable): worth waiting longer, since the
    // alternative is an error screen.
    const BOOL refused = YTKACETVIsRefused(data);
    const CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    // Usually already fetched: it starts when YouTube makes the video's token, before its own request.
    YTKACETVPrefetch(videoID);
    YTKACETVEntry *entry = nil;
    @synchronized (YTKACETVEntries) { entry = YTKACETVEntries[videoID]; }
    long timedOut = entry == nil ? 1 : dispatch_group_wait(entry.group, DISPATCH_TIME_NOW);
    if (timedOut != 0 && entry != nil && NSThread.isMainThread && [YTKACETVHoldable countForObject:videoID] != 0) {
        // Not here yet: the playback request holds its answer instead, so the app doesn't freeze.
        objc_setAssociatedObject(data, YTKACETVHeldKey, entry, OBJC_ASSOCIATION_RETAIN);
        return;
    }
    if (timedOut != 0 && entry != nil) {
        timedOut = dispatch_group_wait(entry.group, dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)((refused ? YTKACETVRescueWaitLimit : YTKACETVWaitLimit) * NSEC_PER_SEC)));
    }
    if (timedOut != 0 && entry != nil && YTKACETVFetchRetrying(videoID) && !refused) {
        // Still working through the bot check's retries: without the TV stream the normal one
        // can stop part way through, so wait a little longer for it.
        const double left = YTKACETVRetryWaitLimit - (CFAbsoluteTimeGetCurrent() - start);
        if (left > 0.0) timedOut = dispatch_group_wait(entry.group, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(left * NSEC_PER_SEC)));
        YTKACEDownloadLog(@"tvplay", @"video=%@ waited longer for the retries: %@", videoID, timedOut ? @"still not ready" : @"ready");
    }
    // It may have finished right as the wait ran out.
    if (timedOut != 0 && entry != nil) timedOut = dispatch_group_wait(entry.group, DISPATCH_TIME_NOW);
    YTKACETVApply(data, videoID, entry, refused, timedOut != 0, (CFAbsoluteTimeGetCurrent() - start) * 1000.0, NO);
}

// Only where leaving a video can be noticed: a held answer must not open a video that was closed.
static BOOL YTKACETVCanHold;

void YTKACETVHoldBegin(NSString *videoID) {
    if (!YTKACETVCanHold || videoID.length == 0 || !NSThread.isMainThread) return;
    if (YTKACETVHoldable == nil) YTKACETVHoldable = [NSCountedSet set];
    [YTKACETVHoldable addObject:videoID];
}

void YTKACETVHoldEnd(NSString *videoID) {
    if (videoID.length != 0) [YTKACETVHoldable removeObject:videoID];
}

void YTKACETVOnCancel(id task, dispatch_block_t block) {
    if (task != nil) objc_setAssociatedObject(task, YTKACETVCancelledKey, block, OBJC_ASSOCIATION_COPY);
}

static void YTKACETVWaitHeld(YTKACETVEntry *entry, NSString *videoID, BOOL refused, CFAbsoluteTime start,
                             BOOL (^cancelled)(void), void (^done)(BOOL timedOut)) {
    if (cancelled()) return;
    const BOOL ready = dispatch_group_wait(entry.group, DISPATCH_TIME_NOW) == 0;
    const double limit = refused || YTKACETVFetchRetrying(videoID) ? YTKACETVHoldRetryLimit : YTKACETVHoldLimit;
    if (ready || CFAbsoluteTimeGetCurrent() - start >= limit) {
        done(!ready);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        YTKACETVWaitHeld(entry, videoID, refused, start, cancelled, done);
    });
}

void YTKACETVFinishHeld(id playbackData, BOOL (^cancelled)(void), void (^deliver)(id playbackData)) {
    id data = YTKACETVGet(YTKACETVGet(playbackData, @"playerResponse"), @"playerData");
    YTKACETVEntry *entry = data != nil ? objc_getAssociatedObject(data, YTKACETVHeldKey) : nil;
    if (entry == nil) {
        deliver(playbackData);
        return;
    }
    id (^rebuild)(void) = objc_getAssociatedObject(data, YTKACETVRebuildKey);
    objc_setAssociatedObject(data, YTKACETVHeldKey, nil, OBJC_ASSOCIATION_RETAIN);
    objc_setAssociatedObject(data, YTKACETVRebuildKey, nil, OBJC_ASSOCIATION_COPY);
    NSString *videoID = YTKACETVGet(YTKACETVGet(data, @"videoDetails"), @"videoId");
    const BOOL refused = YTKACETVIsRefused(data);
    const CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    YTKACETVWaitHeld(entry, videoID, refused, start, ^BOOL {
        const BOOL gone = cancelled();
        if (gone) YTKACEDownloadLog(@"tvplay", @"video=%@ closed while loading", videoID);
        return gone;
    }, ^(BOOL timedOut) {
        const BOOL swapped = YTKACETVApply(data, videoID, entry, refused, timedOut,
                                           (CFAbsoluteTimeGetCurrent() - start) * 1000.0, YES);
        id rebuilt = swapped ? YTKACETVRebuiltPlaybackData(playbackData, rebuild) : nil;
        if (swapped && rebuilt == nil) YTKACEDownloadLog(@"tvplay", @"video=%@ couldn't rebuild the response", videoID);
        deliver(rebuilt ?: playbackData);
    });
}

static IMP YTKACETVOrigCancel;
static void YTKACETVTaskCancel(id self, SEL _cmd) {
    dispatch_block_t block = objc_getAssociatedObject(self, YTKACETVCancelledKey);
    if (block != nil) block();
    ((void (*)(id, SEL))YTKACETVOrigCancel)(self, _cmd);
}

static BOOL YTKACETVApply(id data, NSString *videoID, YTKACETVEntry *entry, BOOL refused, BOOL timedOut,
                          double ms, BOOL held) {
    id tv = timedOut ? nil : entry.response;
    NSString *visitor = timedOut ? nil : entry.visitor;
    if (tv == nil) {
        // Not ready in time: play the normal stream.
        YTKACEDownloadLog(@"tvplay", @"video=%@ not ready after %.0fms%@, normal stream error=%@", videoID, ms,
                          held ? @" held" : @"", timedOut ? @"still fetching" : entry.failure ?: @"none");
        return NO;
    }
    @synchronized (YTKACETVEntries) { [YTKACETVEntries removeObjectForKey:videoID]; }
    id tvStreaming = YTKACETVGet(tv, @"streamingData");
    id tvRequestConfig = YTKACETVGet(YTKACETVGet(YTKACETVGet(tv, @"playerConfig"), @"mediaCommonConfig"),
                                     @"mediaUstreamerRequestConfig");
    SEL hasConfig = NSSelectorFromString(@"hasPlayerConfig");
    if (refused && [data respondsToSelector:hasConfig] && !((BOOL (*)(id, SEL))objc_msgSend)(data, hasConfig)) {
        // A refused response can come without a player config at all: take the TV's.
        YTKACETVSet(data, @"setPlayerConfig:", YTKACETVGet(tv, @"playerConfig"));
    }
    id mediaCommon = YTKACETVGet(YTKACETVGet(data, @"playerConfig"), @"mediaCommonConfig");
    if (tvStreaming == nil || tvRequestConfig == nil || mediaCommon == nil) {
        YTKACEDownloadLog(@"tvplay", @"video=%@ missing parts streaming=%d config=%d common=%d", videoID,
                          tvStreaming != nil, tvRequestConfig != nil, mediaCommon != nil);
        return NO;
    }
    const BOOL setStreaming = YTKACETVSet(data, @"setStreamingData:", tvStreaming);
    // A refused video also needs the TV's "playable" status, or the player still shows the error.
    if (refused) YTKACETVSet(data, @"setPlayabilityStatus:", YTKACETVGet(tv, @"playabilityStatus"));
    const BOOL setConfig = YTKACETVSet(mediaCommon, @"setMediaUstreamerRequestConfig:", tvRequestConfig);
    id swapped = YTKACETVGet(data, @"streamingData");
    SEL setOnesie = NSSelectorFromString(@"setHasOnesieStreamingURL:");
    if ([swapped respondsToSelector:setOnesie]) ((void (*)(id, SEL, BOOL))objc_msgSend)(swapped, setOnesie, NO);
    NSDictionary *identity = @{@"visitor": visitor ?: @"", @"agent": YTKACETVUserAgentForResponse(tv)};
    NSString *streamKey = YTKACETVStreamKey([NSURL URLWithString:YTKACETVGet(swapped, @"serverAbrStreamingURL")]);
    @synchronized (YTKACETVIdentities) {
        if (YTKACETVIdentities.count > 50) [YTKACETVIdentities removeAllObjects];
        if (streamKey.length != 0) YTKACETVIdentities[streamKey] = identity;
        YTKACETVLastIdentity = identity;
    }
    if (!setStreaming || !setConfig) {
        YTKACEDownloadLog(@"tvplay", @"video=%@ swap incomplete streaming=%d config=%d", videoID, setStreaming, setConfig);
    }
    YTKACETVLastVideo = [videoID copy];
    YTKACETVLastSwap = CFAbsoluteTimeGetCurrent();
    // A number, not an object: read it as one.
    SEL expiresGetter = NSSelectorFromString(@"expiresInSeconds");
    NSString *expires = [tvStreaming respondsToSelector:expiresGetter]
        ? [NSString stringWithFormat:@"%lld", ((long long (*)(id, SEL))objc_msgSend)(tvStreaming, expiresGetter)] : nil;
    NSArray *formats = YTKACETVGet(tvStreaming, @"adaptiveFormatsArray");
    YTKACEDownloadLog(@"tvplay", @"video=%@ playing TV stream%@ fetch=%.0fms wait=%.0fms%@ formats=%lu expires=%@s",
                      videoID, refused ? @" (YouTube refused it)" : @"", entry.fetchMs, ms, held ? @" held" : @"",
                      (unsigned long)([formats respondsToSelector:@selector(count)] ? formats.count : 0),
                      expires ?: @"?");
    // Which audio tracks the TV response has, the one YouTube made default marked with *.
    NSMutableOrderedSet<NSString *> *tracks = [NSMutableOrderedSet orderedSet];
    @try {
        for (id format in YTKACETVGet(tvStreaming, @"adaptiveFormatsArray") ?: @[]) {
            id track = [format respondsToSelector:NSSelectorFromString(@"hasAudioTrack")] &&
                ((BOOL (*)(id, SEL))objc_msgSend)(format, NSSelectorFromString(@"hasAudioTrack"))
                ? [format valueForKey:@"audioTrack"] : nil;
            if (track == nil) continue;
            NSString *name = [track valueForKey:@"displayName"];
            BOOL isDefault = [[track valueForKey:@"audioIsDefault"] boolValue];
            [tracks addObject:[NSString stringWithFormat:@"%@%@", name ?: @"?", isDefault ? @"*" : @""]];
        }
    } @catch (__unused NSException *exception) {
    }
    if (tracks.count > 1) {
        YTKACEDownloadLog(@"tvplay", @"video=%@ hl=%@ audio=%@", videoID, YTKACEYouTubeRequestLanguage(),
                          [tracks.array componentsJoinedByString:@", "]);
    }
    return YES;
}

static id YTKACETVInitFull(id self, SEL _cmd, id data, id date, id offline, id state, BOOL trailer,
                           id qoe, id key, id context, id latency, BOOL rental) {
    YTKACETVSwap(data);
    Class made = object_getClass(self);
    YTKACETVSaveRebuild(data, ^id {
        return ((id (*)(id, SEL, id, id, id, id, BOOL, id, id, id, id, BOOL))YTKACETVOrigInitFull)(
            [made alloc], _cmd, data, date, offline, state, trailer, qoe, key, context, latency, rental);
    });
    return ((id (*)(id, SEL, id, id, id, id, BOOL, id, id, id, id, BOOL))YTKACETVOrigInitFull)(
        self, _cmd, data, date, offline, state, trailer, qoe, key, context, latency, rental);
}

static id YTKACETVInitShort(id self, SEL _cmd, id data, id date, id offline, id state, BOOL trailer) {
    YTKACETVSwap(data);
    Class made = object_getClass(self);
    YTKACETVSaveRebuild(data, ^id {
        return ((id (*)(id, SEL, id, id, id, id, BOOL))YTKACETVOrigInitShort)(
            [made alloc], _cmd, data, date, offline, state, trailer);
    });
    return ((id (*)(id, SEL, id, id, id, id, BOOL))YTKACETVOrigInitShort)(
        self, _cmd, data, date, offline, state, trailer);
}

static id YTKACETVInitRental(id self, SEL _cmd, id data, id date, id offline, id state, BOOL trailer,
                             BOOL rental) {
    YTKACETVSwap(data);
    Class made = object_getClass(self);
    YTKACETVSaveRebuild(data, ^id {
        return ((id (*)(id, SEL, id, id, id, id, BOOL, BOOL))YTKACETVOrigInitRental)(
            [made alloc], _cmd, data, date, offline, state, trailer, rental);
    });
    return ((id (*)(id, SEL, id, id, id, id, BOOL, BOOL))YTKACETVOrigInitRental)(
        self, _cmd, data, date, offline, state, trailer, rental);
}

#pragma mark - Stream requests

static BOOL YTKACETVReadVarint(const uint8_t *bytes, NSUInteger length, NSUInteger *offset, uint64_t *value) {
    uint64_t result = 0;
    for (int shift = 0; shift < 64 && *offset < length; shift += 7) {
        const uint8_t byte = bytes[(*offset)++];
        result |= (uint64_t)(byte & 0x7f) << shift;
        if ((byte & 0x80) == 0) {
            *value = result;
            return YES;
        }
    }
    return NO;
}

static void YTKACETVWriteVarint(NSMutableData *data, uint64_t value) {
    while (value >= 0x80) {
        const uint8_t byte = (uint8_t)(value | 0x80);
        [data appendBytes:&byte length:1];
        value >>= 7;
    }
    const uint8_t last = (uint8_t)value;
    [data appendBytes:&last length:1];
}

static void YTKACETVWriteBytes(NSMutableData *data, uint64_t field, NSData *value) {
    YTKACETVWriteVarint(data, (field << 3) | 2);
    YTKACETVWriteVarint(data, value.length);
    [data appendData:value];
}

// Calls block for each field with its raw bytes (key included). Returns NO if the data isn't a message.
static BOOL YTKACETVEachField(NSData *message, void (^block)(uint64_t field, uint8_t wire, NSData *raw, NSData *payload)) {
    const uint8_t *bytes = (const uint8_t *)message.bytes;
    const NSUInteger length = message.length;
    NSUInteger offset = 0;
    while (offset < length) {
        const NSUInteger start = offset;
        uint64_t key = 0;
        if (!YTKACETVReadVarint(bytes, length, &offset, &key)) return NO;
        const uint8_t wire = key & 7;
        NSData *payload = nil;
        if (wire == 0) {
            uint64_t ignored = 0;
            if (!YTKACETVReadVarint(bytes, length, &offset, &ignored)) return NO;
        } else if (wire == 1) {
            offset += 8;
        } else if (wire == 2) {
            uint64_t size = 0;
            if (!YTKACETVReadVarint(bytes, length, &offset, &size) || size > length - offset) return NO;
            payload = [message subdataWithRange:NSMakeRange(offset, (NSUInteger)size)];
            offset += (NSUInteger)size;
        } else if (wire == 5) {
            offset += 4;
        } else {
            return NO;
        }
        if (offset > length) return NO;
        block(key >> 3, wire, [message subdataWithRange:NSMakeRange(start, offset - start)], payload);
    }
    return YES;
}

static NSData *YTKACETVRewriteContext(NSData *context, NSUInteger *dropped) {
    NSMutableData *rebuilt = [NSMutableData data];
    YTKACETVWriteBytes(rebuilt, 1, YTKACETVClientInfo());
    BOOL ok = YTKACETVEachField(context, ^(uint64_t field, __unused uint8_t wire, NSData *raw, __unused NSData *payload) {
        if (field == 1 || field == 2) {
            *dropped += 1;
            return;
        }
        [rebuilt appendData:raw];
    });
    return ok ? rebuilt : nil;
}

static NSData *YTKACETVRewriteBody(NSData *body, NSString **summary) {
    NSMutableData *rebuilt = [NSMutableData data];
    __block BOOL sawContext = NO;
    __block BOOL failed = NO;
    __block NSUInteger dropped = 0;
    BOOL ok = YTKACETVEachField(body, ^(uint64_t field, uint8_t wire, NSData *raw, NSData *payload) {
        if (field == 19 && wire == 2) {
            NSData *context = YTKACETVRewriteContext(payload, &dropped);
            if (context == nil) {
                failed = YES;
                return;
            }
            sawContext = YES;
            YTKACETVWriteBytes(rebuilt, 19, context);
            return;
        }
        [rebuilt appendData:raw];
    });
    if (summary != NULL) *summary = [NSString stringWithFormat:@"ok=%d context=%d dropped=%lu", ok, sawContext, (unsigned long)dropped];
    return ok && sawContext && !failed ? rebuilt : nil;
}

static NSDictionary *YTKACETVIdentityFor(NSURL *URL) {
    NSString *key = YTKACETVStreamKey(URL);
    @synchronized (YTKACETVIdentities) {
        return (key.length != 0 ? YTKACETVIdentities[key] : nil) ?: YTKACETVLastIdentity;
    }
}

NSURLRequest *YTKACETVRewriteStreamRequest(NSURLRequest *request, NSData *rawBody) {
    if (!YTKACETVPlaybackEnabled() || request == nil) return request;
    NSString *URLString = request.URL.absoluteString;
    if (![URLString containsString:@"c=TVHTML5"] || ![request.HTTPMethod.uppercaseString isEqualToString:@"POST"]) {
        return request;
    }
    NSData *body = rawBody.length != 0 ? rawBody : request.HTTPBody;
    NSString *summary = nil;
    NSData *rewritten = body.length != 0 ? YTKACETVRewriteBody(body, &summary) : nil;
    if (rewritten == nil) {
        static NSUInteger logged;
        if (logged++ < 5) YTKACEDownloadLog(@"tvplay", @"request not rewritten body=%lu %@", (unsigned long)body.length, summary ?: @"");
        return request;
    }
    static NSMutableSet<NSString *> *seenStreams;
    NSString *streamKey = YTKACETVStreamKey(request.URL) ?: @"?";
    @synchronized (YTKACETVIdentities) {
        if (seenStreams == nil || seenStreams.count > 50) seenStreams = [NSMutableSet set];
        if (![seenStreams containsObject:streamKey]) {
            [seenStreams addObject:streamKey];
            YTKACEDownloadLog(@"tvplay", @"first stream request id=%@ identity=%@ %@", streamKey,
                              YTKACETVIdentityFor(request.URL) != nil ? @"yes" : @"no", summary ?: @"");
        }
    }
    NSMutableURLRequest *updated = [request mutableCopy];
    updated.HTTPBody = rewritten;
    [updated setValue:nil forHTTPHeaderField:@"Content-Encoding"];
    [updated setValue:nil forHTTPHeaderField:@"Authorization"];
    [updated setValue:nil forHTTPHeaderField:@"X-Goog-Api-Key"];
    NSDictionary *identity = YTKACETVIdentityFor(request.URL);
    NSDictionary *headers = YTKACETVHeaders(identity[@"visitor"]);
    for (NSString *key in headers) [updated setValue:headers[key] forHTTPHeaderField:key];
    if ([identity[@"agent"] length] != 0) [updated setValue:identity[@"agent"] forHTTPHeaderField:@"User-Agent"];
    return updated;
}

void YTKACEInstallTVPlaybackHooks(void) {
    if (!YTKACETVPlaybackEnabled()) return;
    YTKACETVIdentities = [NSMutableDictionary dictionary];
    NSString *response = @"YTPlayerResponse";
    BOOL full = YTKACEInstallInstanceHook(response,
        @"initWithPlayerData:responseDate:offlineStateDate:mutableState:trailer:QOEController:cacheKey:cacheContext:latencyLogger:offlineRentalActivated:",
        (IMP)YTKACETVInitFull, &YTKACETVOrigInitFull);
    BOOL shortInit = YTKACEInstallInstanceHook(response,
        @"initWithPlayerData:responseDate:offlineStateDate:mutableState:trailer:",
        (IMP)YTKACETVInitShort, &YTKACETVOrigInitShort);
    BOOL rental = YTKACEInstallInstanceHook(response,
        @"initWithPlayerData:responseDate:offlineStateDate:mutableState:trailer:offlineRentalActivated:",
        (IMP)YTKACETVInitRental, &YTKACETVOrigInitRental);
    if (!full && !shortInit && !rental) YTKACEDownloadLog(@"tvplay", @"player response hooks not found");
    YTKACETVEntries = [NSMutableDictionary dictionary];
    YTKACETVCanHold = YTKACEInstallInstanceHook(@"YTWatchServiceTask", @"cancel", (IMP)YTKACETVTaskCancel, &YTKACETVOrigCancel);
    // Warm up off the main thread right after launch, before a video can need it: player script,
    // challenge solver, visitor ID.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        YTKACETVFetchPlayerResponse(@"jNQXAC9IVRw", ^(__unused id response, __unused NSString *visitor,
                                                     __unused NSError *error) {});
    });
}
