// YouTube's own volume, separate from the phone's. The player's audio objects
// get their volume multiplied by this level, so it can go quieter than the
// phone or louder than 100%. Starts at 100% every launch.
#import "YouTubeVolume.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>
#import <objc/runtime.h>

static double YTKACEYouTubeVolumeLevel = 1.0;
static NSHashTable *YTKACEYouTubeVolumeTargets;
static const void *YTKACEYouTubeVolumeBaseKey = &YTKACEYouTubeVolumeBaseKey;
static const void *YTKACEYouTubeVolumeIgnoredKey = &YTKACEYouTubeVolumeIgnoredKey;

static IMP OriginalRendererSetVolume;
static IMP OriginalPlayerSetVolume;
static IMP OriginalRendererInit;
static IMP OriginalPlayerInit;
static IMP OriginalPlayerInitWithItem;
static IMP OriginalSynchronizerAddRenderer;

double YTKACEYouTubeVolumeMax(void) {
    double max = [YTKACEPreferenceObject(@"YTKACE.Preference.Gestures.YouTubeVolumeMax") doubleValue];
    return max >= 1.0 ? MIN(8.0, max) : 4.0;
}

double YTKACEYouTubeVolume(void) {
    return YTKACEYouTubeVolumeLevel;
}

static IMP YTKACEYouTubeVolumeOriginal(id target) {
    return [target isKindOfClass:AVPlayer.class] ? OriginalPlayerSetVolume : OriginalRendererSetVolume;
}

static float YTKACEYouTubeVolumeBase(id target) {
    NSNumber *base = objc_getAssociatedObject(target, YTKACEYouTubeVolumeBaseKey);
    return base != nil ? base.floatValue : 1.0f;
}

static void YTKACEYouTubeVolumeApply(id target) {
    IMP original = YTKACEYouTubeVolumeOriginal(target);
    if (original == NULL) return;
    float volume = (float)(YTKACEYouTubeVolumeBase(target) * YTKACEYouTubeVolumeLevel);
    ((void (*)(id, SEL, float))original)(target, @selector(setVolume:), volume);
}

static BOOL YTKACEYouTubeVolumeIgnored(id target) {
    return objc_getAssociatedObject(target, YTKACEYouTubeVolumeIgnoredKey) != nil;
}

void YTKACEYouTubeVolumeIgnore(id player) {
    if (player == nil) return;
    objc_setAssociatedObject(player, YTKACEYouTubeVolumeIgnoredKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    @synchronized (YTKACEYouTubeVolumeTargets) {
        [YTKACEYouTubeVolumeTargets removeObject:player];
    }
    // it may already have been scaled when it was made
    IMP original = YTKACEYouTubeVolumeOriginal(player);
    if (original != NULL) ((void (*)(id, SEL, float))original)(player, @selector(setVolume:), 1.0f);
}

static void YTKACEYouTubeVolumeTrack(id target) {
    if (target == nil || YTKACEYouTubeVolumeIgnored(target)) return;
    @synchronized (YTKACEYouTubeVolumeTargets) {
        if ([YTKACEYouTubeVolumeTargets containsObject:target]) return;
        [YTKACEYouTubeVolumeTargets addObject:target];
    }
    // A player made after the level changed starts at the level too.
    if (YTKACEYouTubeVolumeLevel != 1.0) {
        dispatch_async(dispatch_get_main_queue(), ^{ YTKACEYouTubeVolumeApply(target); });
    }
}

void YTKACESetYouTubeVolume(double level) {
    level = MIN(YTKACEYouTubeVolumeMax(), MAX(0.0, level));
    if (fabs(level - YTKACEYouTubeVolumeLevel) < 0.001) return;
    YTKACEYouTubeVolumeLevel = level;
    NSArray *targets;
    @synchronized (YTKACEYouTubeVolumeTargets) {
        targets = YTKACEYouTubeVolumeTargets.allObjects;
    }
    for (id target in targets) YTKACEYouTubeVolumeApply(target);
    YTKACEDebugLog(@"ytvolume", @"level %.0f%% on %lu players", level * 100.0, (unsigned long)targets.count);
}

static void YTKACERendererSetVolume(id self, SEL _cmd, float volume) {
    objc_setAssociatedObject(self, YTKACEYouTubeVolumeBaseKey, @(volume), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    YTKACEYouTubeVolumeTrack(self);
    ((void (*)(id, SEL, float))OriginalRendererSetVolume)(self, _cmd, (float)(volume * YTKACEYouTubeVolumeLevel));
}

static void YTKACEPlayerSetVolume(id self, SEL _cmd, float volume) {
    if (YTKACEYouTubeVolumeIgnored(self)) {
        ((void (*)(id, SEL, float))OriginalPlayerSetVolume)(self, _cmd, volume);
        return;
    }
    objc_setAssociatedObject(self, YTKACEYouTubeVolumeBaseKey, @(volume), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    YTKACEYouTubeVolumeTrack(self);
    ((void (*)(id, SEL, float))OriginalPlayerSetVolume)(self, _cmd, (float)(volume * YTKACEYouTubeVolumeLevel));
}

static id YTKACERendererInit(id self, SEL _cmd) {
    id result = ((id (*)(id, SEL))OriginalRendererInit)(self, _cmd);
    YTKACEYouTubeVolumeTrack(result);
    return result;
}

static id YTKACEPlayerInit(id self, SEL _cmd) {
    id result = ((id (*)(id, SEL))OriginalPlayerInit)(self, _cmd);
    YTKACEYouTubeVolumeTrack(result);
    return result;
}

static id YTKACEPlayerInitWithItem(id self, SEL _cmd, id item) {
    id result = ((id (*)(id, SEL, id))OriginalPlayerInitWithItem)(self, _cmd, item);
    YTKACEYouTubeVolumeTrack(result);
    return result;
}

static void YTKACESynchronizerAddRenderer(id self, SEL _cmd, id renderer) {
    ((void (*)(id, SEL, id))OriginalSynchronizerAddRenderer)(self, _cmd, renderer);
    if ([renderer isKindOfClass:AVSampleBufferAudioRenderer.class]) YTKACEYouTubeVolumeTrack(renderer);
}

void YTKACEInstallYouTubeVolumeHooks(void) {
    YTKACEYouTubeVolumeTargets = [NSHashTable weakObjectsHashTable];
    YTKACEInstallInstanceHook(@"AVSampleBufferAudioRenderer", @"setVolume:",
                              (IMP)YTKACERendererSetVolume, &OriginalRendererSetVolume);
    YTKACEInstallInstanceHook(@"AVSampleBufferAudioRenderer", @"init",
                              (IMP)YTKACERendererInit, &OriginalRendererInit);
    YTKACEInstallInstanceHook(@"AVSampleBufferRenderSynchronizer", @"addRenderer:",
                              (IMP)YTKACESynchronizerAddRenderer, &OriginalSynchronizerAddRenderer);
    YTKACEInstallInstanceHook(@"AVPlayer", @"setVolume:",
                              (IMP)YTKACEPlayerSetVolume, &OriginalPlayerSetVolume);
    YTKACEInstallInstanceHook(@"AVPlayer", @"init",
                              (IMP)YTKACEPlayerInit, &OriginalPlayerInit);
    YTKACEInstallInstanceHook(@"AVPlayer", @"initWithPlayerItem:",
                              (IMP)YTKACEPlayerInitWithItem, &OriginalPlayerInitWithItem);
}
