// YouTube's own volume, separate from the phone's. The player's audio objects
// get their volume multiplied by this level, so it can go quieter than the
// phone or louder than 100%. The level is saved, and only applies while a
// gesture side is set to YouTube Volume Boost.
#import "YouTubeVolume.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>
#import <objc/runtime.h>

static NSString * const YTKACEYouTubeVolumeLevelKey = @"YTKACE.Preference.Gestures.YouTubeVolumeLevel";
static const NSInteger YTKACEYouTubeVolumeAction = 5;

static double YTKACEYouTubeVolumeLevel = 1.0;
static BOOL YTKACEYouTubeVolumeOn;
static NSHashTable *YTKACEYouTubeVolumeTargets;
static const void *YTKACEYouTubeVolumeBaseKey = &YTKACEYouTubeVolumeBaseKey;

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

static BOOL YTKACEYouTubeVolumeGestureOn(void) {
    return [YTKACEPreferenceObject(@"YTKACE.Preference.Gestures.LeftAction") integerValue] == YTKACEYouTubeVolumeAction ||
        [YTKACEPreferenceObject(@"YTKACE.Preference.Gestures.RightAction") integerValue] == YTKACEYouTubeVolumeAction;
}

// The multiplier actually used on the player: 100% while the gesture is off.
static double YTKACEYouTubeVolumeEffective(void) {
    return YTKACEYouTubeVolumeOn ? YTKACEYouTubeVolumeLevel : 1.0;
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
    float volume = (float)(YTKACEYouTubeVolumeBase(target) * YTKACEYouTubeVolumeEffective());
    ((void (*)(id, SEL, float))original)(target, @selector(setVolume:), volume);
}

static void YTKACEYouTubeVolumeTrack(id target) {
    if (target == nil) return;
    @synchronized (YTKACEYouTubeVolumeTargets) {
        if ([YTKACEYouTubeVolumeTargets containsObject:target]) return;
        [YTKACEYouTubeVolumeTargets addObject:target];
    }
    // A player made after the level changed starts at the level too.
    if (YTKACEYouTubeVolumeEffective() != 1.0) {
        dispatch_async(dispatch_get_main_queue(), ^{ YTKACEYouTubeVolumeApply(target); });
    }
}

static void YTKACEYouTubeVolumeApplyAll(void) {
    NSArray *targets;
    @synchronized (YTKACEYouTubeVolumeTargets) {
        targets = YTKACEYouTubeVolumeTargets.allObjects;
    }
    for (id target in targets) YTKACEYouTubeVolumeApply(target);
    YTKACEDebugLog(@"ytvolume", @"level %.0f%% on=%d on %lu players",
                   YTKACEYouTubeVolumeLevel * 100.0, YTKACEYouTubeVolumeOn, (unsigned long)targets.count);
}

void YTKACESetYouTubeVolume(double level) {
    level = MIN(YTKACEYouTubeVolumeMax(), MAX(0.0, level));
    if (fabs(level - YTKACEYouTubeVolumeLevel) < 0.001) return;
    YTKACEYouTubeVolumeLevel = level;
    // Saved straight to defaults so a swipe doesn't post a change per step.
    [NSUserDefaults.standardUserDefaults setDouble:level forKey:YTKACEYouTubeVolumeLevelKey];
    YTKACEYouTubeVolumeApplyAll();
}

static void YTKACEYouTubeVolumeRefresh(BOOL apply) {
    BOOL on = YTKACEYouTubeVolumeGestureOn();
    double level = MIN(YTKACEYouTubeVolumeMax(), YTKACEYouTubeVolumeLevel);
    if (on == YTKACEYouTubeVolumeOn && fabs(level - YTKACEYouTubeVolumeLevel) < 0.001) return;
    YTKACEYouTubeVolumeOn = on;
    YTKACEYouTubeVolumeLevel = level;
    if (apply) YTKACEYouTubeVolumeApplyAll();
}

static void YTKACERendererSetVolume(id self, SEL _cmd, float volume) {
    objc_setAssociatedObject(self, YTKACEYouTubeVolumeBaseKey, @(volume), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    YTKACEYouTubeVolumeTrack(self);
    ((void (*)(id, SEL, float))OriginalRendererSetVolume)(self, _cmd, (float)(volume * YTKACEYouTubeVolumeEffective()));
}

static void YTKACEPlayerSetVolume(id self, SEL _cmd, float volume) {
    objc_setAssociatedObject(self, YTKACEYouTubeVolumeBaseKey, @(volume), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    YTKACEYouTubeVolumeTrack(self);
    ((void (*)(id, SEL, float))OriginalPlayerSetVolume)(self, _cmd, (float)(volume * YTKACEYouTubeVolumeEffective()));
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
    id saved = [NSUserDefaults.standardUserDefaults objectForKey:YTKACEYouTubeVolumeLevelKey];
    if ([saved isKindOfClass:NSNumber.class]) YTKACEYouTubeVolumeLevel = MAX(0.0, [saved doubleValue]);
    YTKACEYouTubeVolumeRefresh(NO);
    [NSNotificationCenter.defaultCenter addObserverForName:YTKACEPreferencesDidChangeNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification *note) {
        YTKACEYouTubeVolumeRefresh(YES);
    }];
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
