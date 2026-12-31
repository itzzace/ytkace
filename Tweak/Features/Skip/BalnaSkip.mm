#import "SkipInternal.h"
#import "ChannelSkip.h"
#import "SkipCore.h"
#import "SkipTranscript.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"

#import <Foundation/Foundation.h>
#import <math.h>

/*
 * BálnaSkip for the Súlytalan Bálna channel.
 *
 * Reads the Hungarian transcript, finds the "Bálna, te súlytalan …" trigger
 * phrase and jumps forward by the configured skip length as soon as playback
 * reaches it. Undo from the notice returns to where the skip started and
 * holds the trigger until playback has moved past the suppressed range.
 */

@interface YTKACEBalnaSkipState : NSObject
@property(nonatomic, weak) id controller;
@property(nonatomic, copy) NSString *videoID;
@property(nonatomic) NSInteger generation;
@property(nonatomic) BOOL active;
@property(nonatomic) BOOL tracking;
@property(nonatomic, strong) NSDictionary *trigger;
@property(nonatomic, copy) NSString *source;
@property(nonatomic) BOOL armed;
@property(nonatomic) BOOL hasSkipped;
@property(nonatomic) double lastTime;
@property(nonatomic) BOOL suppress;
@property(nonatomic) double suppressUntil;
@property(nonatomic, strong) NSMutableDictionary *lastSkip;
@property(nonatomic) NSInteger skipCount;
@property(nonatomic, strong) NSTimer *timer;
@end

static YTKACEBalnaSkipState *YTKACEBalnaSkipShared(void);
static void YTKACEBalnaSkipEvaluate(id controller, double time, BOOL hasTime);

@implementation YTKACEBalnaSkipState

- (void)stopTimer {
    [self.timer invalidate];
    self.timer = nil;
}

- (void)startTimer {
    if (self.timer != nil || self.controller == nil) return;
    __weak YTKACEBalnaSkipState *weakSelf = self;
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.25 repeats:YES
                                               block:^(__unused NSTimer *firedTimer) {
        YTKACEBalnaSkipState *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        id controller = strongSelf.controller;
        if (controller == nil) return;
        YTKACEBalnaSkipEvaluate(controller, 0.0, NO);
    }];
    self.timer = timer;
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
}

- (void)resetSession {
    [self stopTimer];
    self.controller = nil;
    self.videoID = @"";
    self.active = NO;
    self.tracking = NO;
    self.trigger = nil;
    self.source = nil;
    self.armed = NO;
    self.hasSkipped = NO;
    self.lastTime = 0.0;
    self.suppress = NO;
    self.suppressUntil = 0.0;
    self.lastSkip = nil;
    self.skipCount = 0;
}

@end

static YTKACEBalnaSkipState *YTKACEBalnaSkipShared(void) {
    static YTKACEBalnaSkipState *state;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        state = [YTKACEBalnaSkipState new];
        state.videoID = @"";
    });
    return state;
}

static BOOL YTKACEBalnaSkipIsCurrent(YTKACEBalnaSkipState *state,
                                     id controller,
                                     NSInteger generation,
                                     NSString *videoID) {
    if (state.generation != generation) return NO;
    if (state.controller == nil || state.controller != controller) return NO;
    return [state.videoID isEqualToString:videoID];
}

static void YTKACEBalnaSkipHandleBackward(id controller, YTKACEBalnaSkipState *state, double now) {
    (void)controller;
    if (state.trigger == nil || state.suppress) return;
    const double triggerTime = [state.trigger[@"triggerTime"] doubleValue];
    if (now < triggerTime - 0.5) {
        const BOOL wasArmed = state.armed;
        state.armed = YES;
        if (state.hasSkipped || !wasArmed) {
            YTKACESkipDismissToast();
            [state startTimer];
            YTKACEDebugLog(@"skip", @"balna re-armed at %.2f", now);
        }
    }
}

static BOOL YTKACEBalnaSkipPerform(id controller, YTKACEBalnaSkipState *state, double from) {
    if (!YTKACEFeatureEnabled(YTKACEBalnaSkipEnabledKey)) return NO;
    if (state.trigger == nil || state.controller == nil || controller == nil) return NO;
    if (!isfinite(from)) return NO;
    const double skipSeconds =
        YTKACESkipNormalizeBalnaSeconds(YTKACEPreferenceObject(YTKACEBalnaSkipSecondsKey));
    const double duration = YTKACESkipDuration(controller);
    const double maxTime = (isfinite(duration) && duration > 0.0)
        ? duration - 0.25 : from + skipSeconds;
    const double target = MIN(from + skipSeconds, maxTime);
    if (!isfinite(target) || target <= from + 0.5) return NO;

    state.lastSkip = [@{
        @"from": @(from),
        @"to": @(target),
        @"undone": @NO,
        @"at": @(NSDate.date.timeIntervalSince1970)
    } mutableCopy];
    state.hasSkipped = YES;
    state.skipCount++;
    state.suppress = NO;
    state.suppressUntil = 0.0;
    state.lastTime = target;
    YTKACESkipSeek(controller, target);

    NSString *subtitle = [NSString stringWithFormat:
        YTKACELocalized(@"%@ s forward"), YTKACESkipFormatSeconds(skipSeconds)];
    const NSInteger generation = state.generation;
    NSString *videoID = [state.videoID copy];
    YTKACESkipShowUndoToast(YTKACELocalized(@"Ad skipped"), subtitle, 10.0,
                            YTKACELocalized(@"The ad is playing again"), ^BOOL{
        YTKACEBalnaSkipState *strongState = YTKACEBalnaSkipShared();
        if (strongState.generation != generation ||
            ![strongState.videoID isEqualToString:videoID]) {
            return NO;
        }
        NSMutableDictionary *lastSkip = strongState.lastSkip;
        if (lastSkip == nil || [lastSkip[@"undone"] boolValue]) return NO;
        id current = strongState.controller;
        if (current == nil) return NO;
        lastSkip[@"undone"] = @YES;
        const double originalFrom = [lastSkip[@"from"] doubleValue];
        const double to = [lastSkip[@"to"] doubleValue];
        const double currentSkip =
            YTKACESkipNormalizeBalnaSeconds(YTKACEPreferenceObject(YTKACEBalnaSkipSecondsKey));
        strongState.suppress = YES;
        strongState.suppressUntil = MAX(to + 2.0, originalFrom + currentSkip + 2.0);
        strongState.lastTime = originalFrom;
        YTKACESkipSeek(current, originalFrom);
        YTKACEDebugLog(@"skip", @"balna undo %.2f -> %.2f", to, originalFrom);
        return YES;
    });
    YTKACEDebugLog(@"skip", @"balna skip %.2f -> %.2f (%.1f s)", from, target, skipSeconds);
    return YES;
}

static void YTKACEBalnaSkipEvaluate(id controller, double time, BOOL hasTime) {
    YTKACEBalnaSkipState *state = YTKACEBalnaSkipShared();
    if (controller == nil || state.controller == nil || state.controller != controller) return;
    if (!state.tracking || state.trigger == nil) return;
    if (!YTKACEFeatureEnabled(YTKACEBalnaSkipEnabledKey)) return;
    const double now = hasTime ? time : YTKACESkipCurrentTime(controller);
    if (!isfinite(now) || now < 0.0) return;
    if (YTKACESkipIsAdShowing(controller)) {
        state.lastTime = now;
        return;
    }
    const double previousTime = state.lastTime;
    const BOOL jumpedForward = now - previousTime > 2.5;
    if (now < previousTime - 1.0) {
        YTKACEBalnaSkipHandleBackward(controller, state, now);
    }
    state.lastTime = now;
    if (state.suppress) {
        if (now > state.suppressUntil) state.suppress = NO;
        return;
    }
    if (state.armed) {
        const double triggerTime = [state.trigger[@"triggerTime"] doubleValue];
        if (now >= triggerTime) {
            if (!jumpedForward || now - triggerTime <= 0.5) {
                if (YTKACEBalnaSkipPerform(controller, state, now)) {
                    state.armed = NO;
                    return;
                }
            }
            state.armed = NO;
            YTKACEDebugLog(@"skip", @"balna missed trigger %.2f at %.2f", triggerTime, now);
            return;
        }
    }
    if (now > YTKACESkipBalnaSearchSeconds + 45.0 && state.timer != nil && !state.armed) {
        [state stopTimer];
    }
}

static void YTKACEBalnaSkipHandleTranscript(YTKACEBalnaSkipState *state,
                                            NSDictionary *result,
                                            NSInteger generation,
                                            NSString *videoID,
                                            id controller) {
    if (!YTKACEBalnaSkipIsCurrent(state, controller, generation, videoID)) return;
    if (!YTKACEFeatureEnabled(YTKACEBalnaSkipEnabledKey)) return;
    if (![result[@"ok"] boolValue]) {
        YTKACEDebugLog(@"skip", @"balna transcript failed code=%@", result[@"code"] ?: @"-");
        return;
    }
    NSArray<NSDictionary *> *cues = result[@"cues"];
    if (![cues isKindOfClass:NSArray.class]) return;
    NSString *source = [result[@"source"] isKindOfClass:NSString.class]
        ? result[@"source"] : @"timedtext";
    NSDictionary *trigger = [source isEqualToString:@"panel"]
        ? YTKACESkipFindBalnaPanelTrigger(cues)
        : YTKACESkipFindBalnaTrigger(cues, YTKACESkipBalnaSearchSeconds);
    if (![trigger isKindOfClass:NSDictionary.class]) {
        YTKACEDebugLog(@"skip", @"balna no trigger source=%@ cues=%lu",
                       source, (unsigned long)cues.count);
        return;
    }
    state.source = source;
    state.trigger = trigger;
    state.armed = YES;
    state.tracking = YES;
    const double now = YTKACESkipCurrentTime(controller);
    state.lastTime = now;
    const double triggerTime = [trigger[@"triggerTime"] doubleValue];
    YTKACEDebugLog(@"skip", @"balna armed source=%@ trigger=%.2f now=%.2f",
                   source, triggerTime, now);
    [state startTimer];
    if (isfinite(now) && now >= triggerTime && now - triggerTime <= 12.0) {
        if (YTKACEBalnaSkipPerform(controller, state, now)) state.armed = NO;
    } else if (isfinite(now) && now > triggerTime + 12.0) {
        state.armed = NO;
    }
}

void YTKACEBalnaSkipDidActivate(id controller, NSString *videoID, NSInteger generation) {
    YTKACEBalnaSkipState *state = YTKACEBalnaSkipShared();
    [state resetSession];
    state.controller = controller;
    state.videoID = videoID ?: @"";
    state.generation = generation;
}

void YTKACEBalnaSkipChannelResolved(id controller,
                                    NSString *videoID,
                                    NSInteger generation,
                                    NSString * _Nullable channelId,
                                    NSString * _Nullable handle,
                                    NSString * _Nullable channel,
                                    NSString * _Nullable title) {
    (void)channel;
    (void)title;
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACEBalnaSkipChannelResolved(controller, videoID, generation, channelId,
                                           handle, channel, title);
        });
        return;
    }
    YTKACEBalnaSkipState *state = YTKACEBalnaSkipShared();
    if (!YTKACEBalnaSkipIsCurrent(state, controller, generation, videoID)) return;
    if (!YTKACEFeatureEnabled(YTKACEBalnaSkipEnabledKey)) return;
    if (!YTKACESkipIsTargetBalnaChannel(handle, channelId)) return;
    state.active = YES;
    YTKACEDebugLog(@"skip", @"balna channel matched video=%@", videoID);
    __weak YTKACEBalnaSkipState *weakState = state;
    YTKACESkipFetchTranscript(videoID, controller, ^(NSDictionary *result) {
        YTKACEBalnaSkipState *strongState = weakState;
        if (strongState == nil) return;
        YTKACEBalnaSkipHandleTranscript(strongState, result, generation, videoID, controller);
    });
}

void YTKACEBalnaSkipTimeChanged(id controller, double time) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACEBalnaSkipTimeChanged(controller, time);
        });
        return;
    }
    YTKACEBalnaSkipEvaluate(controller, time, YES);
}
