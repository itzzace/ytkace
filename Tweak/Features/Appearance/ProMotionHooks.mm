#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

static NSString * const YTKACEProMotionKey = @"YTKACE.Preference.App.ProMotion120Hz";
static NSString * const YTKACEMinFramePhoneKey = @"CADisableMinimumFrameDurationOnPhone";
static NSString * const YTKACEMinFrameKey = @"CADisableMinimumFrameDuration";

static IMP YTKACEOrigBundleObjectForInfoKey = NULL;
static IMP YTKACEOrigBundleInfoDictionary = NULL;
static IMP YTKACEOrigDisplayLinkCreate = NULL;
static IMP YTKACEOrigDisplayLinkAddToRunLoop = NULL;
static IMP YTKACEOrigDisplayLinkSetRange = NULL;
static IMP YTKACEOrigDisplayLinkSetFPS = NULL;
static IMP YTKACEOrigLayerAddAnimation = NULL;
static IMP YTKACEOrigAnimationSetRange = NULL;
static IMP YTKACEOrigMTKViewSetFPS = NULL;

static BOOL YTKACEProMotionEnabled(void) {
    return YTKACEFeatureEnabled(YTKACEProMotionKey);
}

static CAFrameRateRange YTKACEProMotionRange(void) {
    return CAFrameRateRangeMake(120.0f, 120.0f, 120.0f);
}

static id YTKACEBundleObjectForInfoDictionaryKey(NSBundle *self, SEL _cmd, NSString *key) {
    if (self == NSBundle.mainBundle && YTKACEProMotionEnabled() &&
        ([key isEqualToString:YTKACEMinFramePhoneKey] ||
         [key isEqualToString:YTKACEMinFrameKey])) {
        return @YES;
    }
    if (YTKACEOrigBundleObjectForInfoKey != NULL) {
        return ((id (*)(id, SEL, NSString *))YTKACEOrigBundleObjectForInfoKey)(self, _cmd, key);
    }
    return nil;
}

static NSDictionary<NSString *, id> *YTKACEBundleInfoDictionary(NSBundle *self, SEL _cmd) {
    NSDictionary<NSString *, id> *info = nil;
    if (YTKACEOrigBundleInfoDictionary != NULL) {
        info = ((NSDictionary<NSString *, id> * (*)(id, SEL))YTKACEOrigBundleInfoDictionary)(self, _cmd);
    }
    if (self == NSBundle.mainBundle && info != nil && YTKACEProMotionEnabled()) {
        if (![info[YTKACEMinFramePhoneKey] boolValue] ||
            ![info[YTKACEMinFrameKey] boolValue]) {
            NSMutableDictionary<NSString *, id> *mutableInfo = [info mutableCopy];
            mutableInfo[YTKACEMinFramePhoneKey] = @YES;
            mutableInfo[YTKACEMinFrameKey] = @YES;
            return [mutableInfo copy];
        }
    }
    return info;
}

static CADisplayLink *YTKACEDisplayLinkCreate(Class self, SEL _cmd, id target, SEL selector) {
    CADisplayLink *link = nil;
    if (YTKACEOrigDisplayLinkCreate != NULL) {
        link = ((CADisplayLink * (*)(Class, SEL, id, SEL))YTKACEOrigDisplayLinkCreate)(
            self, _cmd, target, selector);
    }
    if (link != nil && YTKACEProMotionEnabled()) {
        link.preferredFrameRateRange = YTKACEProMotionRange();
    }
    return link;
}

static void YTKACEDisplayLinkAddToRunLoop(CADisplayLink *self,
                                          SEL _cmd,
                                          NSRunLoop *runloop,
                                          NSRunLoopMode mode) {
    if (YTKACEProMotionEnabled()) {
        self.preferredFrameRateRange = YTKACEProMotionRange();
    }
    if (YTKACEOrigDisplayLinkAddToRunLoop != NULL) {
        ((void (*)(id, SEL, NSRunLoop *, NSRunLoopMode))YTKACEOrigDisplayLinkAddToRunLoop)(
            self, _cmd, runloop, mode);
    }
}

static void YTKACEDisplayLinkSetRange(CADisplayLink *self, SEL _cmd, CAFrameRateRange range) {
    CAFrameRateRange targetRange = YTKACEProMotionEnabled() ? YTKACEProMotionRange() : range;
    if (YTKACEOrigDisplayLinkSetRange != NULL) {
        ((void (*)(id, SEL, CAFrameRateRange))YTKACEOrigDisplayLinkSetRange)(
            self, _cmd, targetRange);
    }
}

static void YTKACEDisplayLinkSetFPS(CADisplayLink *self, SEL _cmd, NSInteger fps) {
    NSInteger targetFPS = YTKACEProMotionEnabled() ? 120 : fps;
    if (YTKACEOrigDisplayLinkSetFPS != NULL) {
        ((void (*)(id, SEL, NSInteger))YTKACEOrigDisplayLinkSetFPS)(self, _cmd, targetFPS);
    }
}

static void YTKACELayerAddAnimation(CALayer *self, SEL _cmd, CAAnimation *anim, NSString *key) {
    if (anim != nil && YTKACEProMotionEnabled()) {
        anim.preferredFrameRateRange = YTKACEProMotionRange();
    }
    if (YTKACEOrigLayerAddAnimation != NULL) {
        ((void (*)(id, SEL, CAAnimation *, NSString *))YTKACEOrigLayerAddAnimation)(
            self, _cmd, anim, key);
    }
}

static void YTKACEAnimationSetRange(CAAnimation *self, SEL _cmd, CAFrameRateRange range) {
    CAFrameRateRange targetRange = YTKACEProMotionEnabled() ? YTKACEProMotionRange() : range;
    if (YTKACEOrigAnimationSetRange != NULL) {
        ((void (*)(id, SEL, CAFrameRateRange))YTKACEOrigAnimationSetRange)(
            self, _cmd, targetRange);
    }
}

static void YTKACEMTKViewSetFPS(id self, SEL _cmd, NSInteger fps) {
    NSInteger targetFPS = YTKACEProMotionEnabled() ? 120 : fps;
    if (YTKACEOrigMTKViewSetFPS != NULL) {
        ((void (*)(id, SEL, NSInteger))YTKACEOrigMTKViewSetFPS)(self, _cmd, targetFPS);
    }
}

void YTKACEInstallProMotionHooks(void) {
    BOOL bundleKey = YTKACEInstallInstanceHook(
        @"NSBundle", @"objectForInfoDictionaryKey:",
        (IMP)YTKACEBundleObjectForInfoDictionaryKey, &YTKACEOrigBundleObjectForInfoKey);
    BOOL bundleDict = YTKACEInstallInstanceHook(
        @"NSBundle", @"infoDictionary",
        (IMP)YTKACEBundleInfoDictionary, &YTKACEOrigBundleInfoDictionary);
    BOOL dlCreate = YTKACEInstallClassHook(
        @"CADisplayLink", @"displayLinkWithTarget:selector:",
        (IMP)YTKACEDisplayLinkCreate, &YTKACEOrigDisplayLinkCreate);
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

    YTKACEDownloadLog(@"promotion",
                      @"hooks bundle=%d/%d dl=%d/%d/%d/%d ca=%d/%d mtk=%d",
                      bundleKey, bundleDict, dlCreate, dlRunLoop, dlRange, dlFPS,
                      layerAnim, animRange, mtkFPS);
}
