#import "../../YTKACE.h"
#import "../../UI/Assets.h"
#import "../Downloads/DownloadLog.h"

#import <Foundation/Foundation.h>
#import <JavaScriptCore/JavaScriptCore.h>

static NSString *YTKACEChallengeScript(NSString *name) {
    NSString *path = [YTKACEAssetsBundle() pathForResource:name ofType:@"js" inDirectory:@"ejs"];
    return path ? [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] : nil;
}

static NSURL *YTKACEChallengeCacheURL(NSString *playerID) {
    NSURL *caches = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory
                                                         inDomains:NSUserDomainMask].firstObject;
    return [caches URLByAppendingPathComponent:
        [NSString stringWithFormat:@"YTKACE-player-ejs9tv-%@.js", playerID]];
}

NSDictionary<NSString *, NSString *> *YTKACESolveChallenges(NSString *playerID, NSString *playerJS,
                                                            NSString *type, NSArray<NSString *> *challenges) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("ytkace.challenge", DISPATCH_QUEUE_SERIAL); });
    __block NSDictionary *result = nil;
    dispatch_sync(queue, ^{ @autoreleasepool {
        static JSContext *context;
        static NSString *failure;
        static NSString *preparedID;
        static NSString *preparedPlayer;
        if (challenges.count == 0) return;
        if (context == nil) {
            NSString *library = YTKACEChallengeScript(@"yt.solver.lib.min");
            NSString *core = YTKACEChallengeScript(@"yt.solver.core.min");
            if (library.length == 0 || core.length == 0) {
                YTKACEDownloadLog(@"nsolver", @"missing solver files lib=%lu core=%lu",
                                  (unsigned long)library.length, (unsigned long)core.length);
                return;
            }
            context = [JSContext new];
            context.exceptionHandler = ^(__unused JSContext *ctx, JSValue *exception) {
                failure = exception.toString;
            };
            [context evaluateScript:library];
            // The solver asks for its parser and printer by name, and comes as
            // a module whose default export is the solver.
            [context evaluateScript:@"var require = function (name) { return (lib.lib || lib)[name]; };"];
            // JavaScriptCore has no structuredClone, which the solver uses on its syntax trees.
            [context evaluateScript:@"if (typeof structuredClone === 'undefined') { var structuredClone = function clone(value) { if (value === null || typeof value !== 'object') return value; if (value instanceof RegExp) return new RegExp(value.source, value.flags); if (value instanceof Date) return new Date(value.getTime()); if (Array.isArray(value)) return value.map(clone); var copy = {}; for (var key in value) if (Object.prototype.hasOwnProperty.call(value, key)) copy[key] = clone(value[key]); return copy; }; }"];
            [context evaluateScript:core];
            [context evaluateScript:@"if (jsc && typeof jsc.default === 'function') jsc = jsc.default;"];
        }
        failure = nil;
        NSURL *cacheURL = playerID.length ? YTKACEChallengeCacheURL(playerID) : nil;
        NSString *prepared = nil;
        if (playerID.length != 0 && [preparedID isEqualToString:playerID]) {
            prepared = preparedPlayer;
        } else if (cacheURL != nil) {
            prepared = [NSString stringWithContentsOfURL:cacheURL encoding:NSUTF8StringEncoding error:nil];
            if (prepared.length != 0) {
                preparedID = playerID;
                preparedPlayer = prepared;
            }
        }
        if (prepared.length == 0 && playerJS.length == 0) return;
        NSDictionary *input = prepared.length
            ? @{@"type": @"preprocessed", @"preprocessed_player": prepared,
                @"requests": @[@{@"type": type, @"challenges": challenges}]}
            : @{@"type": @"player", @"player": playerJS, @"output_preprocessed": @YES,
                @"requests": @[@{@"type": type, @"challenges": challenges}]};
        const CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
        JSValue *output = [context[@"jsc"] callWithArguments:@[input]];
        NSDictionary *value = output.toDictionary;
        NSString *preprocessed = value[@"preprocessed_player"];
        if (preprocessed.length != 0 && cacheURL != nil) {
            [preprocessed writeToURL:cacheURL atomically:YES encoding:NSUTF8StringEncoding error:nil];
            preparedID = playerID;
            preparedPlayer = preprocessed;
        }
        NSDictionary *response = [value[@"responses"] firstObject];
        if ([response[@"type"] isEqual:@"result"]) result = response[@"data"];
        YTKACEDownloadLog(@"nsolver", @"%@ solved=%lu/%lu cached=%d ms=%.0f error=%@", type,
                          (unsigned long)result.count, (unsigned long)challenges.count, prepared.length != 0,
                          (CFAbsoluteTimeGetCurrent() - start) * 1000.0,
                          failure ?: response[@"error"] ?: @"none");
    }});
    return result;
}

NSString *YTKACESolveURLParameterN(NSString *playerID, NSString *playerJS, NSString *URLString) {
    NSRegularExpression *pattern = [NSRegularExpression regularExpressionWithPattern:@"([?&])n=([^&]+)"
                                                                             options:0 error:nil];
    NSTextCheckingResult *match = [pattern firstMatchInString:URLString options:0
                                                        range:NSMakeRange(0, URLString.length)];
    if (match == nil) return URLString;
    NSString *challenge = [URLString substringWithRange:[match rangeAtIndex:2]].stringByRemovingPercentEncoding;
    NSString *solved = YTKACESolveChallenges(playerID, playerJS, @"n", @[challenge ?: @""])[challenge];
    if (solved.length == 0) return URLString;
    NSString *encoded = [solved stringByAddingPercentEncodingWithAllowedCharacters:
                         NSCharacterSet.URLQueryAllowedCharacterSet];
    return [URLString stringByReplacingCharactersInRange:[match rangeAtIndex:2] withString:encoded];
}
