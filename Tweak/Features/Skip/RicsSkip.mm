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
 * RicsSkip for the SecuRicsi channel.
 *
 * Skips the intro (and a sponsor read before it) by finding the first content
 * cue in the Hungarian transcript. Until the transcript arrives, the configured
 * intro length per show is used as a provisional target so short intros do not
 * play through. Undo returns to the start of the intro and disables automatic
 * skipping for the current video; rewinding before the intro does the same.
 */

static const double YTKACERicsSkipProvisionalLead = 1.0;
static const double YTKACERicsSkipProvisionalRefineBack = 3.0;
static const double YTKACERicsSkipProvisionalOvershoot = 1.5;

@interface YTKACERicsSkipState : NSObject
@property(nonatomic, weak) id controller;
@property(nonatomic, copy) NSString *videoID;
@property(nonatomic) NSInteger generation;
@property(nonatomic) BOOL active;
@property(nonatomic, copy) NSString *title;
@property(nonatomic, copy) NSString *type;
@property(nonatomic, copy) NSString *typeLabel;
@property(nonatomic) BOOL hasTarget;
@property(nonatomic) double target;
@property(nonatomic) BOOL hasSeekTarget;
@property(nonatomic) double seekTarget;
@property(nonatomic, copy) NSString *targetSource;
@property(nonatomic, copy) NSString *targetAnchorText;
@property(nonatomic) BOOL sponsorSkipped;
@property(nonatomic) BOOL provisional;
@property(nonatomic) BOOL transcriptPending;
@property(nonatomic) BOOL startedNearZero;
@property(nonatomic) BOOL watcherAttached;
@property(nonatomic) BOOL manualSeek;
@property(nonatomic) double lastTime;
@property(nonatomic, strong) NSMutableDictionary *lastSkip;
@property(nonatomic) BOOL hasSkipped;
@property(nonatomic) NSInteger skipCount;
@property(nonatomic) BOOL autoSkipDisabled;
@property(nonatomic) BOOL undoActive;
@property(nonatomic) NSInteger cleanAdChecks;
@property(nonatomic) BOOL adWasShowing;
@property(nonatomic) NSTimeInterval attachedAt;
@property(nonatomic, strong) NSTimer *timer;
@end

static YTKACERicsSkipState *YTKACERicsSkipShared(void);
static void YTKACERicsSkipEvaluate(id controller, double time, BOOL hasTime);

@implementation YTKACERicsSkipState

- (void)stopTimer {
    [self.timer invalidate];
    self.timer = nil;
}

- (void)startTimer {
    if (self.timer != nil || self.controller == nil) return;
    __weak YTKACERicsSkipState *weakSelf = self;
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.25 repeats:YES
                                               block:^(__unused NSTimer *firedTimer) {
        YTKACERicsSkipState *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        id controller = strongSelf.controller;
        if (controller == nil) return;
        YTKACERicsSkipEvaluate(controller, 0.0, NO);
    }];
    self.timer = timer;
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
}

- (void)resetSession {
    [self stopTimer];
    self.controller = nil;
    self.videoID = @"";
    self.active = NO;
    self.title = @"";
    self.type = nil;
    self.typeLabel = nil;
    self.hasTarget = NO;
    self.target = 0.0;
    self.hasSeekTarget = NO;
    self.seekTarget = 0.0;
    self.targetSource = nil;
    self.targetAnchorText = nil;
    self.sponsorSkipped = NO;
    self.provisional = NO;
    self.transcriptPending = NO;
    self.startedNearZero = NO;
    self.watcherAttached = NO;
    self.manualSeek = NO;
    self.lastTime = 0.0;
    self.lastSkip = nil;
    self.hasSkipped = NO;
    self.skipCount = 0;
    self.autoSkipDisabled = NO;
    self.undoActive = NO;
    self.cleanAdChecks = 0;
    self.adWasShowing = NO;
    self.attachedAt = 0.0;
}

@end

static YTKACERicsSkipState *YTKACERicsSkipShared(void) {
    static YTKACERicsSkipState *state;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        state = [YTKACERicsSkipState new];
        state.videoID = @"";
    });
    return state;
}

static BOOL YTKACERicsSkipIsCurrent(YTKACERicsSkipState *state,
                                    id controller,
                                    NSInteger generation,
                                    NSString *videoID) {
    if (state.generation != generation) return NO;
    if (state.controller == nil || state.controller != controller) return NO;
    return [state.videoID isEqualToString:videoID];
}

static double YTKACERicsIntroSecondsForType(NSString *type) {
    NSString *key = nil;
    if ([type isEqualToString:@"fegyvertarsak"]) key = YTKACERicsIntroFegyvertarsakKey;
    else if ([type isEqualToString:@"ricsast"]) key = YTKACERicsIntroRicsCastKey;
    else if ([type isEqualToString:@"otos"]) key = YTKACERicsIntroOtosKey;
    else if ([type isEqualToString:@"vlog"]) key = YTKACERicsIntroVlogKey;
    id value = key.length != 0 ? YTKACEPreferenceObject(key) : nil;
    return YTKACESkipNormalizeIntroSeconds(value, type);
}

static NSString *YTKACERicsSkipDescribeToast(YTKACERicsSkipState *state) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (state.typeLabel.length != 0) [parts addObject:state.typeLabel];
    if (state.sponsorSkipped) [parts addObject:YTKACELocalized(@"with sponsor")];
    if (state.hasTarget) {
        NSString *clock = YTKACESkipFormatClock(state.target);
        if (state.provisional) {
            [parts addObject:[NSString stringWithFormat:@"%@%@",
                              YTKACELocalized(@"estimate: "), clock]];
        } else {
            [parts addObject:clock];
        }
    }
    return [parts componentsJoinedByString:@" · "];
}

static BOOL YTKACERicsSkipUndo(YTKACERicsSkipState *state,
                               NSInteger generation,
                               NSString *videoID) {
    if (state.generation != generation || ![state.videoID isEqualToString:videoID]) return NO;
    id controller = state.controller;
    NSMutableDictionary *lastSkip = state.lastSkip;
    if (controller == nil || lastSkip == nil || [lastSkip[@"undone"] boolValue]) return NO;
    lastSkip[@"undone"] = @YES;
    state.undoActive = YES;
    state.autoSkipDisabled = YES;
    const double originalFrom = [lastSkip[@"from"] doubleValue];
    state.lastTime = originalFrom;
    YTKACESkipSeek(controller, originalFrom);
    YTKACEDebugLog(@"skip", @"rics undo -> %.2f", originalFrom);
    return YES;
}

static void YTKACERicsSkipShowToast(YTKACERicsSkipState *state,
                                    NSInteger generation,
                                    NSString *videoID) {
    NSString *subtitle = YTKACERicsSkipDescribeToast(state);
    YTKACESkipShowUndoToast(YTKACELocalized(@"Intro skipped"), subtitle, 10.0,
                            YTKACELocalized(@"The intro is playing again"), ^BOOL{
        return YTKACERicsSkipUndo(YTKACERicsSkipShared(), generation, videoID);
    });
}

static BOOL YTKACERicsSkipPerform(id controller,
                                  YTKACERicsSkipState *state,
                                  NSString *reason,
                                  NSNumber *overrideTarget,
                                  NSNumber *overrideSeekTarget,
                                  NSNumber *overrideMinSkip,
                                  NSNumber *overrideMinAdvance,
                                  BOOL allowNear,
                                  BOOL forceProvisional) {
    if (!YTKACEFeatureEnabled(YTKACERicsSkipEnabledKey)) return NO;
    if (state.controller == nil || controller == nil) return NO;
    const BOOL hasOverrideTarget = overrideTarget != nil;
    if (!state.hasTarget && !hasOverrideTarget) return NO;
    const double target = hasOverrideTarget ? overrideTarget.doubleValue : state.target;
    if (!isfinite(target)) return NO;
    if (YTKACESkipIsAdShowing(controller)) return NO;
    const double from = YTKACESkipCurrentTime(controller);
    if (!isfinite(from)) return NO;
    double seekTarget = target;
    if (overrideSeekTarget != nil) seekTarget = overrideSeekTarget.doubleValue;
    else if (state.hasSeekTarget) seekTarget = state.seekTarget;
    if (!allowNear && from >= target - 0.35) return NO;
    const double minSkip = overrideMinSkip != nil
        ? overrideMinSkip.doubleValue : YTKACESkipRicsMinSkipSeconds;
    if (target - from < minSkip) return NO;
    const double duration = YTKACESkipDuration(controller);
    const double maxTime = (isfinite(duration) && duration > 0.0)
        ? duration - 0.25 : seekTarget;
    const double to = MAX(0.0, MIN(seekTarget, maxTime));
    const double minAdvance = overrideMinAdvance != nil
        ? overrideMinAdvance.doubleValue : 0.4;
    if (!isfinite(to) || to <= from + minAdvance) return NO;
    const BOOL provisional = forceProvisional || state.transcriptPending;
    if (provisional) {
        state.provisional = YES;
        state.targetSource = @"provisional";
    } else {
        state.provisional = NO;
    }
    state.lastSkip = [@{
        @"from": @(from),
        @"to": @(to),
        @"at": @(NSDate.date.timeIntervalSince1970),
        @"undone": @NO,
        @"provisional": @(provisional),
        @"reason": reason ?: @"auto"
    } mutableCopy];
    state.hasSkipped = YES;
    state.skipCount++;
    state.autoSkipDisabled = NO;
    state.undoActive = NO;
    state.lastTime = to;
    YTKACESkipSeek(controller, to);
    YTKACERicsSkipShowToast(state, state.generation, state.videoID);
    YTKACEDebugLog(@"skip", @"rics skip (%@) %.2f -> %.2f target=%.2f source=%@",
                   reason ?: @"auto", from, to, target, state.targetSource ?: @"-");
    return YES;
}

static BOOL YTKACERicsSkipPerformProvisional(id controller,
                                             YTKACERicsSkipState *state,
                                             double target) {
    if (!YTKACEFeatureEnabled(YTKACERicsSkipEnabledKey)) return NO;
    if (state.controller == nil || controller == nil) return NO;
    if (state.autoSkipDisabled || state.undoActive) return NO;
    if (state.manualSeek || !state.startedNearZero) return NO;
    const double from = YTKACESkipCurrentTime(controller);
    if (!isfinite(from)) return NO;
    state.hasTarget = YES;
    state.target = target;
    state.hasSeekTarget = YES;
    state.seekTarget = target;
    state.targetSource = @"provisional";
    state.provisional = YES;
    if (from >= target - 0.05) {
        state.hasSkipped = YES;
        state.lastSkip = [@{
            @"from": @(from),
            @"to": @(target),
            @"at": @(NSDate.date.timeIntervalSince1970),
            @"undone": @NO,
            @"provisional": @YES,
            @"reason": @"provisional"
        } mutableCopy];
        YTKACERicsSkipShowToast(state, state.generation, state.videoID);
        return YES;
    }
    return YTKACERicsSkipPerform(controller, state, @"provisional",
                                 @(target), @(target), @(0.05), @(0.05), YES, YES);
}

static void YTKACERicsSkipHandleBackward(YTKACERicsSkipState *state, double now) {
    if (!state.hasTarget) return;
    if (now < state.target - 0.5 && !state.undoActive) {
        if (state.hasSkipped ||
            NSDate.date.timeIntervalSince1970 - state.attachedAt > 2.0) {
            state.autoSkipDisabled = YES;
            YTKACESkipDismissToast();
            YTKACEDebugLog(@"skip", @"rics rewound before intro at %.2f", now);
        }
    }
}

static void YTKACERicsSkipEvaluate(id controller, double time, BOOL hasTime) {
    YTKACERicsSkipState *state = YTKACERicsSkipShared();
    if (controller == nil || state.controller == nil || state.controller != controller) return;
    if (!YTKACEFeatureEnabled(YTKACERicsSkipEnabledKey)) return;
    const double now = hasTime ? time : YTKACESkipCurrentTime(controller);
    if (!isfinite(now) || now < 0.0) return;

    if (YTKACESkipIsAdShowing(controller)) {
        state.adWasShowing = YES;
        state.cleanAdChecks = 0;
        state.lastTime = now;
        return;
    }
    if (state.adWasShowing) {
        state.cleanAdChecks++;
        if (state.cleanAdChecks < 2) {
            state.lastTime = now;
            return;
        }
        state.adWasShowing = NO;
        state.cleanAdChecks = 0;
    }

    const double previousTime = state.lastTime;
    if (previousTime > 0.0 && now < previousTime - 1.0) {
        state.manualSeek = YES;
        YTKACERicsSkipHandleBackward(state, now);
    }
    if (previousTime > 0.0 && now - previousTime > 3.0 && !state.hasSkipped) {
        state.manualSeek = YES;
    }
    state.lastTime = now;

    if (!state.hasTarget) return;

    if (state.autoSkipDisabled || state.undoActive) {
        if (now > state.target + 15.0) [state stopTimer];
        return;
    }

    if (!state.hasSkipped && YTKACESkipIsPlaying(controller)) {
        if (now >= state.target - 0.35) {
            YTKACEDebugLog(@"skip", @"rics %@ at %.2f",
                           now <= state.target + 12.0 ? @"intro already ended" : @"missed intro",
                           now);
            [state stopTimer];
            return;
        }
        if (state.target - now >= YTKACESkipRicsMinSkipSeconds) {
            if (YTKACERicsSkipPerform(controller, state, @"auto",
                                      nil, nil, nil, nil, NO, NO)) {
                return;
            }
        }
    }

    if (state.hasSkipped && now > state.target + 15.0) [state stopTimer];
}

static void YTKACERicsSkipHandleTranscript(YTKACERicsSkipState *state,
                                           NSDictionary *result,
                                           NSInteger generation,
                                           NSString *videoID,
                                           id controller,
                                           BOOL cameFromTitle,
                                           NSString * _Nullable initialType) {
    if (!YTKACERicsSkipIsCurrent(state, controller, generation, videoID)) return;
    if (!YTKACEFeatureEnabled(YTKACERicsSkipEnabledKey)) return;
    state.transcriptPending = NO;

    NSString *type = initialType;
    BOOL showFromTitle = cameFromTitle;
    NSArray<NSDictionary *> *cues = nil;
    const BOOL ok = [result[@"ok"] boolValue];
    if (ok) {
        id titleValue = result[@"title"];
        if ([titleValue isKindOfClass:NSString.class] && [(NSString *)titleValue length] != 0) {
            NSString *titleType = YTKACESkipClassifyTitle(titleValue);
            if (titleType != nil) {
                type = titleType;
                showFromTitle = YES;
                state.title = titleValue;
            } else if (state.title.length == 0) {
                state.title = titleValue;
            }
        }
        id cuesValue = result[@"cues"];
        if ([cuesValue isKindOfClass:NSArray.class]) cues = cuesValue;
        if (!showFromTitle && cues.count != 0) {
            NSString *transcriptType = YTKACESkipInferTypeFromTranscript(cues);
            if (transcriptType != nil && ![transcriptType isEqualToString:@"vlog"]) {
                type = transcriptType;
            }
        }
    }
    if (type == nil && state.title.length != 0) type = @"vlog";
    if (type == nil) {
        YTKACEDebugLog(@"skip", @"rics no type, ok=%d transcript=%@",
                       ok, result[@"source"] ?: @"-");
        return;
    }
    const double introSeconds = YTKACERicsIntroSecondsForType(type);
    NSDictionary *targetResult = (ok && cues.count != 0)
        ? YTKACESkipFindRicsSkipTarget(cues, type, introSeconds)
        : nil;
    if (targetResult == nil) {
        targetResult = YTKACESkipBuildFallbackTarget(type, introSeconds);
    }
    if (targetResult == nil) return;

    NSMutableDictionary *previousSkip = nil;
    if (state.hasSkipped && state.lastSkip != nil &&
        ![state.lastSkip[@"undone"] boolValue]) {
        previousSkip = state.lastSkip;
    }
    const BOOL autoAllowed = !state.autoSkipDisabled && !state.undoActive;
    const double now = YTKACESkipCurrentTime(controller);
    NSString *transcriptSource = [result[@"source"] isKindOfClass:NSString.class]
        ? result[@"source"] : nil;

    state.type = type;
    state.typeLabel = targetResult[@"typeLabel"];
    state.hasTarget = YES;
    state.target = [targetResult[@"target"] doubleValue];
    state.hasSeekTarget = YES;
    state.seekTarget = [targetResult[@"seekTime"] doubleValue];
    state.targetSource = targetResult[@"source"];
    id anchor = targetResult[@"anchorText"];
    state.targetAnchorText = [anchor isKindOfClass:NSString.class] ? anchor : nil;
    state.sponsorSkipped = [targetResult[@"sponsorSkipped"] boolValue];
    state.provisional = NO;
    YTKACEDebugLog(@"skip", @"rics target type=%@ target=%.2f source=%@ transcript=%@ sponsor=%d",
                   type, state.target, state.targetSource ?: @"-",
                   transcriptSource ?: @"none", state.sponsorSkipped);

    if (!autoAllowed) {
        YTKACESkipUpdateToastSubtitle(YTKACERicsSkipDescribeToast(state));
        return;
    }

    if (previousSkip != nil && [previousSkip[@"provisional"] boolValue] && isfinite(now)) {
        if (state.target > now + 0.5) {
            const double oldFrom = [previousSkip[@"from"] doubleValue];
            if (YTKACERicsSkipPerform(controller, state, @"transcript-refine",
                                      @(state.target), @(state.seekTarget),
                                      @0.4, @0.3, NO, NO)) {
                // Undo should still return to the start of the intro.
                if (state.lastSkip != nil) state.lastSkip[@"from"] = @(oldFrom);
                YTKACESkipUpdateToastSubtitle(YTKACERicsSkipDescribeToast(state));
                [state startTimer];
                return;
            }
        } else if (now - state.target > 0.15 &&
                   now - state.target <= YTKACERicsSkipProvisionalRefineBack &&
                   now - [previousSkip[@"to"] doubleValue] <= YTKACERicsSkipProvisionalOvershoot) {
            const double to = MAX(0.0, MIN(state.seekTarget, state.target - 0.15));
            if (to < now - 0.3) {
                previousSkip[@"to"] = @(to);
                previousSkip[@"provisional"] = @NO;
                state.lastTime = to;
                YTKACESkipSeek(controller, to);
                YTKACESkipUpdateToastSubtitle(YTKACERicsSkipDescribeToast(state));
                [state startTimer];
                YTKACEDebugLog(@"skip", @"rics refined %.2f -> %.2f", now, to);
                return;
            }
        }
        previousSkip[@"provisional"] = @NO;
        YTKACESkipUpdateToastSubtitle(YTKACERicsSkipDescribeToast(state));
    }

    if (state.autoSkipDisabled || state.undoActive) return;
    if (!isfinite(now)) return;
    if (now >= state.target + 12.0) {
        YTKACEDebugLog(@"skip", @"rics missed intro after transcript now=%.2f target=%.2f",
                       now, state.target);
        return;
    }
    if (now < state.target - 0.35) {
        if (YTKACESkipIsPlaying(controller)) {
            if (!YTKACERicsSkipPerform(controller, state, @"auto",
                                       nil, nil, nil, nil, NO, NO)) {
                YTKACEDebugLog(@"skip", @"rics armed at %.2f target=%.2f",
                               now, state.target);
            }
        } else {
            YTKACEDebugLog(@"skip", @"rics armed while paused at %.2f", now);
        }
        [state startTimer];
        return;
    }
    if (!state.hasSkipped) {
        YTKACEDebugLog(@"skip", @"rics intro already ended at %.2f", now);
    }
}

void YTKACERicsSkipDidActivate(id controller, NSString *videoID, NSInteger generation) {
    YTKACERicsSkipState *state = YTKACERicsSkipShared();
    [state resetSession];
    state.controller = controller;
    state.videoID = videoID ?: @"";
    state.generation = generation;
}

void YTKACERicsSkipChannelResolved(id controller,
                                   NSString *videoID,
                                   NSInteger generation,
                                   NSString * _Nullable channelId,
                                   NSString * _Nullable handle,
                                   NSString * _Nullable channel,
                                   NSString * _Nullable title) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACERicsSkipChannelResolved(controller, videoID, generation, channelId,
                                          handle, channel, title);
        });
        return;
    }
    YTKACERicsSkipState *state = YTKACERicsSkipShared();
    if (!YTKACERicsSkipIsCurrent(state, controller, generation, videoID)) return;
    if (!YTKACEFeatureEnabled(YTKACERicsSkipEnabledKey)) return;
    if (!YTKACESkipIsTargetRicsChannel(handle, channel, channelId)) return;

    state.active = YES;
    state.title = [title isKindOfClass:NSString.class] ? title : @"";
    state.attachedAt = NSDate.date.timeIntervalSince1970;
    NSString *type = YTKACESkipClassifyChannelTitle(state.title);
    const BOOL showFromTitle = YTKACESkipClassifyTitle(state.title) != nil;
    YTKACEDebugLog(@"skip", @"rics channel matched video=%@ title=%@ type=%@",
                   videoID, state.title, type ?: @"-");

    BOOL earlyMissed = NO;
    if (type != nil) {
        const double introSeconds = YTKACERicsIntroSecondsForType(type);
        NSDictionary *provisional = YTKACESkipBuildFallbackTarget(type, introSeconds);
        if (provisional != nil) {
            state.type = type;
            state.typeLabel = provisional[@"typeLabel"];
            state.hasTarget = YES;
            state.target = [provisional[@"target"] doubleValue];
            state.hasSeekTarget = YES;
            state.seekTarget = [provisional[@"seekTime"] doubleValue];
            state.targetSource = @"provisional";
            state.provisional = YES;
            state.transcriptPending = YES;
            state.targetAnchorText = nil;
            state.sponsorSkipped = NO;
            state.autoSkipDisabled = NO;
            state.undoActive = NO;
            state.manualSeek = NO;
            state.hasSkipped = NO;
            state.lastSkip = nil;
            const double earlyNow = YTKACESkipCurrentTime(controller);
            if (!state.watcherAttached) {
                state.startedNearZero = earlyNow < 2.0;
                state.watcherAttached = YES;
            }
            state.lastTime = earlyNow;
            [state startTimer];
            if (isfinite(earlyNow) && earlyNow >= state.target + 12.0) {
                state.transcriptPending = NO;
                earlyMissed = YES;
                YTKACEDebugLog(@"skip", @"rics missed before transcript now=%.2f", earlyNow);
            } else if (isfinite(earlyNow) && earlyNow < state.target - 0.35) {
                if (YTKACESkipIsPlaying(controller) &&
                    earlyNow >= state.target - YTKACERicsSkipProvisionalLead) {
                    YTKACERicsSkipPerformProvisional(controller, state, state.target);
                }
            }
        }
    }
    if (earlyMissed) return;

    __weak YTKACERicsSkipState *weakState = state;
    YTKACESkipFetchTranscript(videoID, controller, ^(NSDictionary *result) {
        YTKACERicsSkipState *strongState = weakState;
        if (strongState == nil) return;
        YTKACERicsSkipHandleTranscript(strongState, result, generation, videoID,
                                       controller, showFromTitle, type);
    });
}

void YTKACERicsSkipTimeChanged(id controller, double time) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACERicsSkipTimeChanged(controller, time);
        });
        return;
    }
    YTKACERicsSkipEvaluate(controller, time, YES);
}
