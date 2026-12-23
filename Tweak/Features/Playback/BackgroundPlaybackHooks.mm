#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import <UIKit/UIKit.h>
#import <MediaPlayer/MediaPlayer.h>
#import <dlfcn.h>
#import "../Downloads/DownloadLog.h"

static IMP OriginalPlayableInBackground;
static IMP OriginalMLPlayableInBackground;
static IMP OriginalBackgroundEnabled;
static IMP OriginalPlayableInPiP;

static BOOL YTKACEBackgroundBoolean(id receiver, SEL selector) {
    if (YTKACEFeatureEnabled(YTKACEBackgroundPlaybackKey)) {
        return YES;
    }

    IMP original = NULL;
    if ([NSStringFromSelector(selector) isEqualToString:@"isPlayableInBackground"]) {
        original = OriginalPlayableInBackground;
    } else if ([NSStringFromSelector(selector) isEqualToString:@"playableInBackground"]) {
        original = OriginalMLPlayableInBackground;
    } else {
        original = OriginalBackgroundEnabled;
    }
    return original == NULL
        ? NO
        : ((BOOL (*)(id, SEL))original)(receiver, selector);
}

static BOOL YTKACEPlayableInPiP(id receiver, SEL selector) {
    if (YTKACEFeatureEnabled(YTKACEBackgroundPlaybackKey) || YTKACEFeatureEnabled(YTKACEPiPKey)) return YES;
    return OriginalPlayableInPiP != NULL &&
        ((BOOL (*)(id, SEL))OriginalPlayableInPiP)(receiver, selector);
}

// With background play on, iOS puts YouTube's Now Playing in the Dynamic
// Island even while the app is open. Hold the info back while the app is
// active and hand it over as soon as the app resigns active.
static IMP OriginalSetNowPlayingInfo;
static NSDictionary *YTKACEHeldNowPlaying;
static BOOL YTKACEAppActive;

// Tapping the lock screen player or the Dynamic Island opens the app MediaRemote has as the
// Now Playing session's parent. On sideloaded installs that isn't the installed app (and our
// sideload fix reports YouTube's own ID), so nothing opens. Point it at the bundle ID on disk.
static void YTKACEFixNowPlayingParent(void) {
    static NSString *installed;
    static void *(*getOrigin)(void);
    static void (*setParent)(void *, CFStringRef);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *plist = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Info.plist"];
        installed = [[NSDictionary dictionaryWithContentsOfFile:plist][@"CFBundleIdentifier"] copy];
        void *handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
        if (handle != NULL) {
            getOrigin = (void *(*)(void))dlsym(handle, "MRMediaRemoteGetLocalOrigin");
            setParent = (void (*)(void *, CFStringRef))dlsym(handle, "MRMediaRemoteSetParentApplication");
        }
        YTKACEDebugLog(@"nowplaying", @"now playing parent=%@ api=%d/%d", installed, getOrigin != NULL, setParent != NULL);
    });
    if (installed.length == 0 || getOrigin == NULL || setParent == NULL) return;
    void *origin = getOrigin();
    if (origin != NULL) setParent(origin, (__bridge CFStringRef)installed);
}

static void YTKACESetNowPlaying(id center, SEL selector, NSDictionary *info) {
    if (info != nil) dispatch_async(dispatch_get_main_queue(), ^{ YTKACEFixNowPlayingParent(); });
    if (YTKACEAppActive && YTKACEFeatureEnabled(YTKACEBackgroundPlaybackKey)) {
        @synchronized ([MPNowPlayingInfoCenter class]) {
            YTKACEHeldNowPlaying = [info copy];
        }
        ((void (*)(id, SEL, NSDictionary *))OriginalSetNowPlayingInfo)(center, selector, nil);
        return;
    }
    ((void (*)(id, SEL, NSDictionary *))OriginalSetNowPlayingInfo)(center, selector, info);
}

static void YTKACEReleaseNowPlaying(void) {
    NSDictionary *info;
    @synchronized ([MPNowPlayingInfoCenter class]) {
        info = YTKACEHeldNowPlaying;
        YTKACEHeldNowPlaying = nil;
    }
    if (info == nil || OriginalSetNowPlayingInfo == NULL) return;
    ((void (*)(id, SEL, NSDictionary *))OriginalSetNowPlayingInfo)(
        [MPNowPlayingInfoCenter defaultCenter], @selector(setNowPlayingInfo:), info);
    YTKACEFixNowPlayingParent();
}

static void YTKACEInstallNowPlayingHold(void) {
    if (!YTKACEInstallInstanceHook(@"MPNowPlayingInfoCenter",
                                   @"setNowPlayingInfo:",
                                   (IMP)YTKACESetNowPlaying,
                                   &OriginalSetNowPlayingInfo)) return;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
                     queue:[NSOperationQueue mainQueue] usingBlock:^(__unused NSNotification *note) {
        YTKACEAppActive = YES;
        if (!YTKACEFeatureEnabled(YTKACEBackgroundPlaybackKey)) return;
        MPNowPlayingInfoCenter *center = [MPNowPlayingInfoCenter defaultCenter];
        NSDictionary *current = center.nowPlayingInfo;
        if (current != nil) center.nowPlayingInfo = current;
    }];
    [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil
                     queue:[NSOperationQueue mainQueue] usingBlock:^(__unused NSNotification *note) {
        YTKACEAppActive = NO;
        YTKACEReleaseNowPlaying();
    }];
}

void YTKACEInstallBackgroundPlaybackHooks(void) {
    YTKACEInstallNowPlayingHold();
    YTKACEInstallInstanceHook(@"YTIPlayabilityStatus",
                              @"isPlayableInPictureInPicture",
                              (IMP)YTKACEPlayableInPiP,
                              &OriginalPlayableInPiP);
    YTKACEInstallInstanceHook(@"YTIPlayabilityStatus",
                              @"isPlayableInBackground",
                              (IMP)YTKACEBackgroundBoolean,
                              &OriginalPlayableInBackground);
    YTKACEInstallInstanceHook(@"MLVideo",
                              @"playableInBackground",
                              (IMP)YTKACEBackgroundBoolean,
                              &OriginalMLPlayableInBackground);
    if (!YTKACEInstallInstanceHook(
            @"YTIBackgroundOfflineSettingCategoryEntryRenderer",
            @"isBackgroundEnabled",
            (IMP)YTKACEBackgroundBoolean,
            &OriginalBackgroundEnabled)) {
        YTKACEAddInstanceMethod(
            @"YTIBackgroundOfflineSettingCategoryEntryRenderer",
            @"isBackgroundEnabled",
            (IMP)YTKACEBackgroundBoolean,
            "B@:"
        );
    }
}
