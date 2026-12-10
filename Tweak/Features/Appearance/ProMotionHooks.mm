#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"

#import <CoreFoundation/CoreFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#include <atomic>

static NSString * const YTKACEProMotionKey = @"YTKACE.Preference.App.ProMotion120Hz";
static NSString * const YTKACEMinFramePhoneKey = @"CADisableMinimumFrameDurationOnPhone";
static NSString * const YTKACEMinFrameKey = @"CADisableMinimumFrameDuration";

static std::atomic<bool> YTKACEProMotionCached{false};
static std::atomic<bool> YTKACELowPowerCached{false};

static IMP YTKACEOrigDisplayLinkCreate = NULL;
static IMP YTKACEOrigScreenDisplayLinkCreate = NULL;
static IMP YTKACEOrigDisplayLinkAddToRunLoop = NULL;
static IMP YTKACEOrigDisplayLinkSetRange = NULL;
static IMP YTKACEOrigDisplayLinkSetFPS = NULL;
static IMP YTKACEOrigLayerAddAnimation = NULL;
static IMP YTKACEOrigAnimationSetRange = NULL;
static IMP YTKACEOrigMTKViewSetFPS = NULL;
static IMP YTKACEOrigWindowSendEvent = NULL;

static inline BOOL YTKACEProMotionEnabled(void) {
    return YTKACEProMotionCached.load(std::memory_order_relaxed) ? YES : NO;
}

static inline BOOL YTKACELowPowerEnabled(void) {
    return YTKACELowPowerCached.load(std::memory_order_relaxed) ? YES : NO;
}

static inline CAFrameRateRange YTKACEProMotionRange(void) {
    return CAFrameRateRangeMake(120.0f, 120.0f, 120.0f);
}

static inline BOOL YTKACEShouldUpgradeRange(CAFrameRateRange range) {
    // Already requesting >= 120Hz: skip redundant writes.
    if (range.minimum >= 120.0f && range.maximum >= 120.0f && range.preferred >= 120.0f) {
        return NO;
    }
    // Unspecified / default range {0, 0, 0}: upgrade to 120Hz.
    if (range.minimum == 0.0f && range.maximum == 0.0f && range.preferred == 0.0f) {
        return YES;
    }
    // Upgrade standard 60Hz+ / adaptive ranges while preserving intentional slow
    // background tickers (e.g. 1-24fps timers or ambient effects).
    return range.maximum >= 60.0f || range.preferred >= 60.0f;
}

static inline BOOL YTKACEShouldUpgradeFPS(NSInteger fps) {
    return fps == 0 || fps >= 60;
}

static void YTKACEApplyInfoPlistProMotionKeys(void) {
    CFBundleRef mainBundle = CFBundleGetMainBundle();
    if (mainBundle == NULL) return;
    id info = (__bridge id)CFBundleGetInfoDictionary(mainBundle);
    if ([info respondsToSelector:@selector(setObject:forKey:)]) {
        @try {
            [info setObject:@YES forKey:YTKACEMinFramePhoneKey];
            [info setObject:@YES forKey:YTKACEMinFrameKey];
        } @catch (__unused NSException *exception) {
        }
    }
}

static void YTKACEApplyDisplayLinkRange(CADisplayLink *link, BOOL force) {
    if (link == nil) return;
    @try {
        if (!force &&
            [link respondsToSelector:@selector(preferredFrameRateRange)] &&
            !YTKACEShouldUpgradeRange(link.preferredFrameRateRange)) {
            return;
        }
        if (YTKACEOrigDisplayLinkSetRange != NULL) {
            ((void (*)(id, SEL, CAFrameRateRange))YTKACEOrigDisplayLinkSetRange)(
                link, @selector(setPreferredFrameRateRange:), YTKACEProMotionRange());
        } else if ([link respondsToSelector:@selector(setPreferredFrameRateRange:)]) {
            link.preferredFrameRateRange = YTKACEProMotionRange();
        }
    } @catch (__unused NSException *exception) {
    }
}

static BOOL YTKACEAnimationNeedsUpgrade(CAAnimation *anim, NSUInteger depth) {
    if (anim == nil || depth >= 4 || ![anim isKindOfClass:CAAnimation.class]) return NO;
    if ([anim respondsToSelector:@selector(preferredFrameRateRange)] &&
        YTKACEShouldUpgradeRange(anim.preferredFrameRateRange)) {
        return YES;
    }
    if ([anim isKindOfClass:CAAnimationGroup.class]) {
        for (CAAnimation *child in ((CAAnimationGroup *)anim).animations) {
            if (YTKACEAnimationNeedsUpgrade(child, depth + 1)) return YES;
        }
    }
    return NO;
}

static CAAnimation *YTKACEUpgradedAnimationCopy(CAAnimation *anim, NSUInteger depth) {
    if (anim == nil || depth >= 4 || ![anim isKindOfClass:CAAnimation.class]) return anim;
    if (!YTKACEAnimationNeedsUpgrade(anim, depth)) return anim;
    @try {
        // CoreAnimation frequently passes immutable/read-only animations (e.g. from
        // implicit CALayer setters like CAShapeLayer setFillColor:). Mutating them in
        // place raises an uncaught NSInternalInconsistencyException in CAAnimation_setter.
        // Always mutate a fresh mutable copy instead.
        CAAnimation *copy = [anim copy];
        if (copy == nil || ![copy isKindOfClass:CAAnimation.class]) return anim;

        if ([copy respondsToSelector:@selector(preferredFrameRateRange)] &&
            YTKACEShouldUpgradeRange(copy.preferredFrameRateRange)) {
            if (YTKACEOrigAnimationSetRange != NULL) {
                ((void (*)(id, SEL, CAFrameRateRange))YTKACEOrigAnimationSetRange)(
                    copy, @selector(setPreferredFrameRateRange:), YTKACEProMotionRange());
            } else if ([copy respondsToSelector:@selector(setPreferredFrameRateRange:)]) {
                copy.preferredFrameRateRange = YTKACEProMotionRange();
            }
        }

        if ([copy isKindOfClass:CAAnimationGroup.class]) {
            CAAnimationGroup *group = (CAAnimationGroup *)copy;
            NSArray<CAAnimation *> *children = group.animations;
            if (children.count > 0) {
                NSMutableArray<CAAnimation *> *upgraded =
                    [NSMutableArray arrayWithCapacity:children.count];
                for (CAAnimation *child in children) {
                    [upgraded addObject:YTKACEUpgradedAnimationCopy(child, depth + 1) ?: child];
                }
                group.animations = upgraded;
            }
        }

        return copy;
    } @catch (__unused NSException *exception) {
        return anim;
    }
}

@interface YTKACEProMotionBooster : NSObject
@property(nonatomic, strong) CADisplayLink *displayLink;
@property(nonatomic, assign) CFTimeInterval boostUntil;
+ (instancetype)shared;
- (void)pokeWithScreen:(UIScreen *)screen;
- (void)pause;
@end

@implementation YTKACEProMotionBooster

+ (instancetype)shared {
    static YTKACEProMotionBooster *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [YTKACEProMotionBooster new];
    });
    return instance;
}

- (void)ensureDisplayLinkOnMainThread {
    if (self.displayLink != nil) return;
    CADisplayLink *link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    if (link == nil) return;
    YTKACEApplyDisplayLinkRange(link, YES);
    link.paused = YES;
    [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    self.displayLink = link;
}

- (void)pokeWithScreen:(UIScreen *)screen {
    if (!NSThread.isMainThread) return;
    if (!YTKACEProMotionEnabled() || YTKACELowPowerEnabled()) {
        if (self.displayLink != nil && !self.displayLink.isPaused) {
            self.displayLink.paused = YES;
        }
        return;
    }
    NSInteger maxFPS = screen != nil ? screen.maximumFramesPerSecond : 120;
    if (maxFPS <= 60) {
        if (self.displayLink != nil && !self.displayLink.isPaused) {
            self.displayLink.paused = YES;
        }
        return;
    }
    [self ensureDisplayLinkOnMainThread];
    if (self.displayLink == nil) return;
    self.boostUntil = CACurrentMediaTime() + 2.5;
    if (self.displayLink.isPaused) {
        self.displayLink.paused = NO;
    }
}

- (void)tick:(CADisplayLink *)link {
    if (!YTKACEProMotionEnabled() ||
        YTKACELowPowerEnabled() ||
        CACurrentMediaTime() >= self.boostUntil) {
        link.paused = YES;
    }
}

- (void)pause {
    void (^stop)(void) = ^{
        if (self.displayLink != nil && !self.displayLink.isPaused) {
            self.displayLink.paused = YES;
        }
    };
    if (NSThread.isMainThread) {
        stop();
    } else {
        dispatch_async(dispatch_get_main_queue(), stop);
    }
}

@end

static void YTKACERefreshLowPowerState(void) {
    BOOL lowPower = NSProcessInfo.processInfo.isLowPowerModeEnabled;
    YTKACELowPowerCached.store(lowPower ? true : false, std::memory_order_relaxed);
    if (lowPower) {
        [[YTKACEProMotionBooster shared] pause];
    }
}

static void YTKACERefreshProMotionState(void) {
    BOOL enabled = YTKACEFeatureEnabled(YTKACEProMotionKey);
    YTKACEProMotionCached.store(enabled ? true : false, std::memory_order_relaxed);
    if (enabled) {
        YTKACEApplyInfoPlistProMotionKeys();
    } else {
        [[YTKACEProMotionBooster shared] pause];
    }
}

static CADisplayLink *YTKACEDisplayLinkCreate(Class self, SEL _cmd, id target, SEL selector) {
    CADisplayLink *link = nil;
    if (YTKACEOrigDisplayLinkCreate != NULL) {
        link = ((CADisplayLink * (*)(Class, SEL, id, SEL))YTKACEOrigDisplayLinkCreate)(
            self, _cmd, target, selector);
    }
    if (link != nil && YTKACEProMotionEnabled()) {
        YTKACEApplyDisplayLinkRange(link, YES);
    }
    return link;
}

static CADisplayLink *YTKACEScreenDisplayLinkCreate(UIScreen *self,
                                                    SEL _cmd,
                                                    id target,
                                                    SEL selector) {
    CADisplayLink *link = nil;
    if (YTKACEOrigScreenDisplayLinkCreate != NULL) {
        link = ((CADisplayLink * (*)(id, SEL, id, SEL))YTKACEOrigScreenDisplayLinkCreate)(
            self, _cmd, target, selector);
    }
    if (link != nil && YTKACEProMotionEnabled()) {
        YTKACEApplyDisplayLinkRange(link, YES);
    }
    return link;
}

static void YTKACEDisplayLinkAddToRunLoop(CADisplayLink *self,
                                          SEL _cmd,
                                          NSRunLoop *runloop,
                                          NSRunLoopMode mode) {
    if (YTKACEProMotionEnabled()) {
        YTKACEApplyDisplayLinkRange(self, NO);
    }
    if (YTKACEOrigDisplayLinkAddToRunLoop != NULL) {
        ((void (*)(id, SEL, NSRunLoop *, NSRunLoopMode))YTKACEOrigDisplayLinkAddToRunLoop)(
            self, _cmd, runloop, mode);
    }
}

static void YTKACEDisplayLinkSetRange(CADisplayLink *self, SEL _cmd, CAFrameRateRange range) {
    CAFrameRateRange targetRange =
        (YTKACEProMotionEnabled() && YTKACEShouldUpgradeRange(range))
            ? YTKACEProMotionRange()
            : range;
    if (YTKACEOrigDisplayLinkSetRange != NULL) {
        ((void (*)(id, SEL, CAFrameRateRange))YTKACEOrigDisplayLinkSetRange)(
            self, _cmd, targetRange);
    }
}

static void YTKACEDisplayLinkSetFPS(CADisplayLink *self, SEL _cmd, NSInteger fps) {
    if (YTKACEProMotionEnabled() && YTKACEShouldUpgradeFPS(fps)) {
        if (YTKACEOrigDisplayLinkSetRange != NULL) {
            YTKACEApplyDisplayLinkRange(self, YES);
            return;
        }
        fps = 120;
    }
    if (YTKACEOrigDisplayLinkSetFPS != NULL) {
        ((void (*)(id, SEL, NSInteger))YTKACEOrigDisplayLinkSetFPS)(self, _cmd, fps);
    }
}

static void YTKACELayerAddAnimation(CALayer *self, SEL _cmd, CAAnimation *anim, NSString *key) {
    CAAnimation *targetAnim = anim;
    if (YTKACEProMotionEnabled() && anim != nil) {
        targetAnim = YTKACEUpgradedAnimationCopy(anim, 0);
    }
    if (YTKACEOrigLayerAddAnimation != NULL) {
        ((void (*)(id, SEL, CAAnimation *, NSString *))YTKACEOrigLayerAddAnimation)(
            self, _cmd, targetAnim, key);
    }
}

static void YTKACEAnimationSetRange(CAAnimation *self, SEL _cmd, CAFrameRateRange range) {
    CAFrameRateRange targetRange =
        (YTKACEProMotionEnabled() && YTKACEShouldUpgradeRange(range))
            ? YTKACEProMotionRange()
            : range;
    if (YTKACEOrigAnimationSetRange != NULL) {
        ((void (*)(id, SEL, CAFrameRateRange))YTKACEOrigAnimationSetRange)(
            self, _cmd, targetRange);
    }
}

static void YTKACEMTKViewSetFPS(id self, SEL _cmd, NSInteger fps) {
    NSInteger targetFPS =
        (YTKACEProMotionEnabled() && YTKACEShouldUpgradeFPS(fps)) ? 120 : fps;
    if (YTKACEOrigMTKViewSetFPS != NULL) {
        ((void (*)(id, SEL, NSInteger))YTKACEOrigMTKViewSetFPS)(self, _cmd, targetFPS);
    }
}

static void YTKACEWindowSendEvent(UIWindow *self, SEL _cmd, UIEvent *event) {
    if (YTKACEProMotionEnabled() && !YTKACELowPowerEnabled() && event != nil &&
        (event.type == UIEventTypeTouches || event.type == UIEventTypeScroll)) {
        UIScreen *screen = self.windowScene.screen ?: self.screen;
        [[YTKACEProMotionBooster shared] pokeWithScreen:screen];
    }
    if (YTKACEOrigWindowSendEvent != NULL) {
        ((void (*)(id, SEL, UIEvent *))YTKACEOrigWindowSendEvent)(self, _cmd, event);
    }
}

void YTKACEInstallProMotionHooks(void) {
    YTKACERefreshLowPowerState();
    YTKACERefreshProMotionState();

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:YTKACEPreferencesDidChangeNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
        NSString *changedKey = note.userInfo[@"key"];
        if (changedKey == nil || [changedKey isEqualToString:YTKACEProMotionKey]) {
            YTKACERefreshProMotionState();
        }
    }];
    [center addObserverForName:NSProcessInfoPowerStateDidChangeNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
        (void)note;
        YTKACERefreshLowPowerState();
    }];
    [center addObserverForName:UIApplicationDidEnterBackgroundNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
        (void)note;
        [[YTKACEProMotionBooster shared] pause];
    }];
    [center addObserverForName:UIApplicationWillResignActiveNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
        (void)note;
        [[YTKACEProMotionBooster shared] pause];
    }];

    BOOL dlCreate = YTKACEInstallClassHook(
        @"CADisplayLink", @"displayLinkWithTarget:selector:",
        (IMP)YTKACEDisplayLinkCreate, &YTKACEOrigDisplayLinkCreate);
    BOOL screenDLCreate = YTKACEInstallInstanceHook(
        @"UIScreen", @"displayLinkWithTarget:selector:",
        (IMP)YTKACEScreenDisplayLinkCreate, &YTKACEOrigScreenDisplayLinkCreate);
    BOOL dlRunLoop = YTKACEInstallInstanceHook(
        @"CADisplayLink", @"addToRunLoop:forMode:",
        (IMP)YTKACEDisplayLinkAddToRunLoop, &YTKACEOrigDisplayLinkAddToRunLoop);
    BOOL dlRange = YTKACEInstallInstanceHook(
        @"CADisplayLink", @"setPreferredFrameRateRange:",
        (IMP)YTKACEDisplayLinkSetRange, &YTKACEOrigDisplayLinkSetRange);
    BOOL dlFPS = YTKACEInstallInstanceHook(
        @"CADisplayLink", @"setPreferredFramesPerSecond:",
        (IMP)YTKACEDisplayLinkSetFPS, &YTKACEOrigDisplayLinkSetFPS);
    BOOL layerAnim = YTKACEInstallInstanceHook(
        @"CALayer", @"addAnimation:forKey:",
        (IMP)YTKACELayerAddAnimation, &YTKACEOrigLayerAddAnimation);
    BOOL animRange = YTKACEInstallInstanceHook(
        @"CAAnimation", @"setPreferredFrameRateRange:",
        (IMP)YTKACEAnimationSetRange, &YTKACEOrigAnimationSetRange);
    BOOL mtkFPS = YTKACEInstallInstanceHook(
        @"MTKView", @"setPreferredFramesPerSecond:",
        (IMP)YTKACEMTKViewSetFPS, &YTKACEOrigMTKViewSetFPS);
    BOOL winEvent = YTKACEInstallInstanceHook(
        @"UIWindow", @"sendEvent:",
        (IMP)YTKACEWindowSendEvent, &YTKACEOrigWindowSendEvent);

    YTKACEDownloadLog(@"promotion",
                      @"hooks enabled=%d lpm=%d dl=%d/%d/%d/%d/%d ca=%d/%d mtk=%d win=%d",
                      YTKACEProMotionEnabled(), YTKACELowPowerEnabled(),
                      dlCreate, screenDLCreate, dlRunLoop, dlRange, dlFPS,
                      layerAnim, animRange, mtkFPS, winEvent);
}
