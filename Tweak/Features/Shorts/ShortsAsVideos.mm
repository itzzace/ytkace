// Open Shorts as Videos: a tapped Short opens on the regular watch page. The
// command router hooks in QueueHooks.mm pass every command through
// YTKACEShortsAsVideoCommand before YouTube handles it.
#import "../../YTKACE.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"

#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>

static NSString *const YTKACEShortsAsVideosKey =
    @"YTKACE.Preference.Shorts.OpenAsVideos";

// ReelVideoType values that have no watch page.
enum {
    YTKACEReelVideoTypeAd = 3,
    YTKACEReelVideoTypePost = 10
};

static id YTKACEShortsMessage(NSString *className) {
    Class cls = NSClassFromString(className);
    return [cls respondsToSelector:@selector(message)]
        ? ((id (*)(id, SEL))objc_msgSend)(cls, @selector(message)) : nil;
}

static id YTKACEShortsReelEndpoint(id command) {
    SEL has = NSSelectorFromString(@"hasReelWatchEndpoint");
    SEL getter = NSSelectorFromString(@"reelWatchEndpoint");
    if (![command respondsToSelector:getter]) return nil;
    if ([command respondsToSelector:has] &&
        !((BOOL (*)(id, SEL))objc_msgSend)(command, has)) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(command, getter);
}

static int32_t YTKACEShortsVideoType(id endpoint) {
    SEL selector = NSSelectorFromString(@"videoType");
    if (![endpoint respondsToSelector:selector]) return 0;
    return ((int32_t (*)(id, SEL))objc_msgSend)(endpoint, selector);
}

// Returns the command unchanged unless it opens one specific Short. A command
// without a video ID opens the Shorts feed, so it is left alone.
id YTKACEShortsAsVideoCommand(id command) {
    if (command == nil || !YTKACEFeatureEnabled(YTKACEShortsAsVideosKey)) return command;
    @try {
        id reel = YTKACEShortsReelEndpoint(command);
        if (reel == nil) return command;
        const int32_t type = YTKACEShortsVideoType(reel);
        if (type == YTKACEReelVideoTypeAd || type == YTKACEReelVideoTypePost) return command;
        NSString *videoID = [reel valueForKey:@"videoId"];
        if (![videoID isKindOfClass:NSString.class] || videoID.length != 11) return command;

        id endpoint = YTKACEShortsMessage(@"YTIWatchEndpoint");
        id watch = YTKACEShortsMessage(@"YTICommand");
        if (endpoint == nil || watch == nil) return command;
        [endpoint setValue:videoID forKey:@"videoId"];
        [watch setValue:endpoint forKey:@"watchEndpoint"];
        YTKACEDebugLog(@"shorts", @"opening %@ as a video", videoID);
        return watch;
    } @catch (__unused NSException *exception) {
        return command;
    }
}
