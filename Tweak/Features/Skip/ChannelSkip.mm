#import "ChannelSkip.h"
#import "SkipInternal.h"
#import "../Interface/AiSList.h"
#import "../Downloads/DownloadLog.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"
#import "../../UI/Assets.h"
#import "../../UI/Notice.h"

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <math.h>
#import <objc/message.h>
#import <objc/runtime.h>

NSString * const YTKACEBalnaSkipEnabledKey = @"YTKACE.Preference.Skip.Balna.Enabled";
NSString * const YTKACEBalnaSkipSecondsKey = @"YTKACE.Preference.Skip.Balna.Seconds";
NSString * const YTKACERicsSkipEnabledKey = @"YTKACE.Preference.Skip.Rics.Enabled";
NSString * const YTKACERicsIntroFegyvertarsakKey =
    @"YTKACE.Preference.Skip.Rics.Intro.Fegyvertarsak";
NSString * const YTKACERicsIntroRicsCastKey =
    @"YTKACE.Preference.Skip.Rics.Intro.RicsCast";
NSString * const YTKACERicsIntroOtosKey =
    @"YTKACE.Preference.Skip.Rics.Intro.Otos";
NSString * const YTKACERicsIntroVlogKey =
    @"YTKACE.Preference.Skip.Rics.Intro.Vlog";

#pragma mark - Player helpers

id YTKACESkipValue(id object, NSArray<NSString *> *names) {
    if (object == nil) return nil;
    if ([object isKindOfClass:NSDictionary.class]) {
        for (NSString *name in names) {
            id value = ((NSDictionary *)object)[name];
            if (value != nil && ![value isKindOfClass:NSNull.class]) return value;
        }
        return nil;
    }
    for (NSString *name in names) {
        SEL selector = NSSelectorFromString(name);
        if ([object respondsToSelector:selector]) {
            id value = ((id (*)(id, SEL))objc_msgSend)(object, selector);
            if (value != nil) return value;
        }
    }
    return nil;
}

BOOL YTKACESkipBool(id object, NSArray<NSString *> *names) {
    if (object == nil) return NO;
    if ([object isKindOfClass:NSDictionary.class]) {
        for (NSString *name in names) {
            id value = ((NSDictionary *)object)[name];
            if (value != nil && ![value isKindOfClass:NSNull.class]) return [value boolValue];
        }
        return NO;
    }
    for (NSString *name in names) {
        SEL selector = NSSelectorFromString(name);
        if ([object respondsToSelector:selector]) {
            return ((BOOL (*)(id, SEL))objc_msgSend)(object, selector);
        }
    }
    return NO;
}

double YTKACESkipDouble(id object, NSArray<NSString *> *names) {
    if (object == nil) return 0.0;
    if ([object isKindOfClass:NSDictionary.class]) {
        for (NSString *name in names) {
            id value = ((NSDictionary *)object)[name];
            if ([value isKindOfClass:NSNumber.class]) return [value doubleValue];
        }
        return 0.0;
    }
    for (NSString *name in names) {
        SEL selector = NSSelectorFromString(name);
        if ([object respondsToSelector:selector]) {
            return ((double (*)(id, SEL))objc_msgSend)(object, selector);
        }
    }
    return 0.0;
}

BOOL YTKACESkipIsAdShowing(id controller) {
    if (controller == nil) return NO;
    NSArray<NSString *> *names = @[@"isPlayingAd", @"isPlayingAdIntro", @"isPlayingAdSurvey"];
    if (YTKACESkipBool(controller, names)) return YES;
    id video = YTKACESkipValue(controller, @[@"activeVideo"]);
    return YTKACESkipBool(video, names);
}

BOOL YTKACESkipIsPlaying(id controller) {
    if (controller == nil) return NO;
    SEL stateSelector = NSSelectorFromString(@"playerState");
    if ([controller respondsToSelector:stateSelector]) {
        return ((long long (*)(id, SEL))objc_msgSend)(controller, stateSelector) == 3;
    }
    SEL playingSelector = NSSelectorFromString(@"isPlaying");
    if ([controller respondsToSelector:playingSelector]) {
        return ((BOOL (*)(id, SEL))objc_msgSend)(controller, playingSelector);
    }
    return YES;
}

double YTKACESkipCurrentTime(id controller) {
    const double time = YTKACESkipDouble(controller, @[@"currentVideoMediaTime", @"mediaTime"]);
    return isfinite(time) ? time : 0.0;
}

double YTKACESkipDuration(id controller) {
    const double duration = YTKACESkipDouble(controller, @[
        @"currentVideoTotalMediaTime", @"currentVideoTotalTime",
        @"currentVideoDuration", @"totalMediaTime"
    ]);
    return isfinite(duration) ? duration : 0.0;
}

void YTKACESkipSeek(id controller, double time) {
    if (controller == nil || !isfinite(time)) return;
    SEL simple = NSSelectorFromString(@"seekToTime:");
    if ([controller respondsToSelector:simple]) {
        ((void (*)(id, SEL, double))objc_msgSend)(controller, simple, time);
        return;
    }
    SEL detailed = NSSelectorFromString(@"seekToTime:seekSource:");
    if ([controller respondsToSelector:detailed]) {
        ((void (*)(id, SEL, double, NSInteger))objc_msgSend)(controller, detailed, time, 0);
    }
}

#pragma mark - Undo toast

static __weak UIView *YTKACESkipToastBanner;
static __weak UILabel *YTKACESkipToastDetailLabel;
static __weak UIButton *YTKACESkipToastUndoButton;
static NSInteger YTKACESkipToastGeneration = 0;
static BOOL YTKACESkipToastUndone = NO;
static const void *YTKACESkipToastTargetKey = &YTKACESkipToastTargetKey;

@interface YTKACESkipToastTarget : NSObject
@property(nonatomic, copy) BOOL (^undoHandler)(void);
@property(nonatomic, copy) NSString *undoneSubtitle;
@property(nonatomic) NSInteger generation;
@property(nonatomic, weak) UIView *banner;
@property(nonatomic, weak) UILabel *titleLabel;
@property(nonatomic, weak) UILabel *detailLabel;
@property(nonatomic, weak) UIButton *undoButton;
- (void)undoTapped;
@end

static void YTKACESkipHideToastAnimated(void);

@implementation YTKACESkipToastTarget
- (void)undoTapped {
    if (YTKACESkipToastUndone || self.generation != YTKACESkipToastGeneration) return;
    const BOOL undone = self.undoHandler != nil ? self.undoHandler() : NO;
    if (!undone) return;
    YTKACESkipToastUndone = YES;
    self.titleLabel.text = YTKACELocalized(@"Undone");
    self.detailLabel.text = self.undoneSubtitle;
    [self.undoButton removeFromSuperview];
    if (YTKACESkipToastDetailLabel == self.detailLabel) {
        YTKACESkipToastUndoButton = nil;
    }
    [self.banner.superview layoutIfNeeded];
    const NSInteger generation = self.generation;
    __weak UIView *banner = self.banner;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation == YTKACESkipToastGeneration &&
            banner != nil && YTKACESkipToastBanner == banner) {
            YTKACESkipHideToastAnimated();
        }
    });
}
@end

static UIViewController *YTKACESkipTopController(void) {
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] ||
            scene.activationState != UISceneActivationStateForegroundActive) {
            continue;
        }
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isKeyWindow) {
                window = candidate;
                break;
            }
        }
    }
    UIViewController *controller = window.rootViewController;
    while (controller.presentedViewController != nil) {
        controller = controller.presentedViewController;
    }
    if ([controller isKindOfClass:UINavigationController.class]) {
        controller = ((UINavigationController *)controller).visibleViewController;
    } else if ([controller isKindOfClass:UITabBarController.class]) {
        controller = ((UITabBarController *)controller).selectedViewController;
    }
    return controller;
}

static void YTKACESkipClearToastReferences(void) {
    YTKACESkipToastBanner = nil;
    YTKACESkipToastDetailLabel = nil;
    YTKACESkipToastUndoButton = nil;
    YTKACESkipToastUndone = NO;
}

static void YTKACESkipHideToastAnimated(void) {
    YTKACESkipToastGeneration++;
    UIView *banner = YTKACESkipToastBanner;
    YTKACESkipClearToastReferences();
    if (banner == nil) return;
    [UIView animateWithDuration:0.25 delay:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState |
                                UIViewAnimationOptionCurveEaseIn
                     animations:^{
        banner.alpha = 0.0;
        banner.transform = CGAffineTransformScale(banner.transform, 0.96, 0.96);
    } completion:^(__unused BOOL finished) {
        [banner removeFromSuperview];
    }];
}

void YTKACESkipDismissToast(void) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ YTKACESkipDismissToast(); });
        return;
    }
    UIView *banner = YTKACESkipToastBanner;
    YTKACESkipToastGeneration++;
    YTKACESkipClearToastReferences();
    if (banner == nil) return;
    [UIView animateWithDuration:0.18 delay:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState |
                                UIViewAnimationOptionCurveEaseIn
                     animations:^{
        banner.alpha = 0.0;
    } completion:^(__unused BOOL finished) {
        [banner removeFromSuperview];
    }];
}

void YTKACESkipShowUndoToast(NSString *title,
                             NSString *subtitle,
                             NSTimeInterval duration,
                             NSString *undoneSubtitle,
                             BOOL (^undoHandler)(void)) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACESkipShowUndoToast(title, subtitle, duration, undoneSubtitle, undoHandler);
        });
        return;
    }
    UIViewController *presenter = YTKACESkipTopController();
    UIView *host = presenter.view;
    if (host == nil || host.window == nil) return;

    UIView *previous = YTKACESkipToastBanner;
    YTKACESkipToastGeneration++;
    YTKACESkipClearToastReferences();
    [previous removeFromSuperview];

    const NSInteger generation = YTKACESkipToastGeneration;
    UIView *banner = [UIView new];
    banner.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.94];
    banner.layer.cornerRadius = 12.0;
    banner.layer.cornerCurve = kCACornerCurveContinuous;
    banner.translatesAutoresizingMaskIntoConstraints = NO;
    banner.accessibilityLabel = title;

    UILabel *titleLabel = [UILabel new];
    titleLabel.text = title;
    titleLabel.textColor = UIColor.whiteColor;
    titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    titleLabel.numberOfLines = 1;

    UILabel *detailLabel = [UILabel new];
    detailLabel.text = subtitle;
    detailLabel.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
    detailLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightRegular];
    detailLabel.numberOfLines = 1;
    detailLabel.adjustsFontSizeToFitWidth = YES;
    detailLabel.minimumScaleFactor = 0.8;

    UIStackView *copy = [[UIStackView alloc] initWithArrangedSubviews:@[titleLabel, detailLabel]];
    copy.axis = UILayoutConstraintAxisVertical;
    copy.alignment = UIStackViewAlignmentLeading;
    copy.spacing = 2.0;

    UIButton *undo = [UIButton buttonWithType:UIButtonTypeSystem];
    [undo setTitle:YTKACELocalized(@"Undo") forState:UIControlStateNormal];
    [undo setTitleColor:YTKACEAccentColor() forState:UIControlStateNormal];
    undo.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    [undo setContentCompressionResistancePriority:UILayoutPriorityRequired
                                   forAxis:UILayoutConstraintAxisHorizontal];
    [undo setContentHuggingPriority:UILayoutPriorityRequired
                     forAxis:UILayoutConstraintAxisHorizontal];

    YTKACESkipToastTarget *target = [YTKACESkipToastTarget new];
    target.undoHandler = undoHandler;
    target.undoneSubtitle = undoneSubtitle;
    target.generation = generation;
    target.banner = banner;
    target.titleLabel = titleLabel;
    target.detailLabel = detailLabel;
    target.undoButton = undo;
    [undo addTarget:target action:@selector(undoTapped)
   forControlEvents:UIControlEventTouchUpInside];
    objc_setAssociatedObject(undo, YTKACESkipToastTargetKey, target,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:@[copy, undo]];
    content.axis = UILayoutConstraintAxisHorizontal;
    content.alignment = UIStackViewAlignmentCenter;
    content.spacing = 16.0;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [banner addSubview:content];
    YTKACEApplyGlassBackground(banner, YES);
    [host addSubview:banner];

    UILayoutGuide *safe = host.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [banner.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [banner.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-54.0],
        [banner.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-28.0],
        [content.topAnchor constraintEqualToAnchor:banner.topAnchor constant:11.0],
        [content.leadingAnchor constraintEqualToAnchor:banner.leadingAnchor constant:16.0],
        [content.trailingAnchor constraintEqualToAnchor:banner.trailingAnchor constant:-14.0],
        [content.bottomAnchor constraintEqualToAnchor:banner.bottomAnchor constant:-11.0]
    ]];

    YTKACESkipToastBanner = banner;
    YTKACESkipToastDetailLabel = detailLabel;
    YTKACESkipToastUndoButton = undo;
    YTKACESkipToastUndone = NO;

    banner.alpha = 0.0;
    banner.transform = CGAffineTransformMakeScale(0.96, 0.96);
    [UIView animateWithDuration:0.25 delay:0.0
                        options:UIViewAnimationOptionCurveEaseOut |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        banner.alpha = 1.0;
        banner.transform = CGAffineTransformIdentity;
    } completion:nil];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                   (int64_t)(MAX(1.0, duration) * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation == YTKACESkipToastGeneration &&
            YTKACESkipToastBanner == banner) {
            YTKACESkipHideToastAnimated();
        }
    });
}

void YTKACESkipUpdateToastSubtitle(NSString *subtitle) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ YTKACESkipUpdateToastSubtitle(subtitle); });
        return;
    }
    if (YTKACESkipToastUndone) return;
    UILabel *label = YTKACESkipToastDetailLabel;
    if (label != nil && subtitle.length != 0) label.text = subtitle;
}

#pragma mark - Video dispatch

static __weak id YTKACESkipLastController;
static NSString *YTKACESkipLastVideoID;
static NSInteger YTKACESkipGeneration = 0;
static id YTKACESkipObserver;

static id YTKACESkipPathValue(id object, NSArray<NSString *> *path) {
    id node = object;
    for (NSString *key in path) {
        if (node == nil) return nil;
        node = YTKACESkipValue(node, @[key]);
    }
    return node;
}

// The player response already carries channel and title, so the common case
// needs no oEmbed request before the skip can be armed.
static NSDictionary<NSString *, NSString *> *YTKACESkipLocalVideoDetails(id controller,
                                                                        NSString *videoID) {
    if (controller == nil) return nil;
    NSArray<NSArray<NSString *> *> *paths = @[
        @[@"contentPlayerResponse", @"playerData", @"videoDetails"],
        @[@"playerResponse", @"playerData", @"videoDetails"],
        @[@"contentPlayerResponse", @"videoDetails"],
        @[@"playerResponse", @"videoDetails"],
        @[@"activeVideo", @"videoData", @"videoDetails"],
        @[@"activeVideo", @"videoDetails"],
        @[@"playerData", @"videoDetails"]
    ];
    for (NSArray<NSString *> *path in paths) {
        id details = YTKACESkipPathValue(controller, path);
        if (details == nil) continue;
        id detailID = YTKACESkipValue(details, @[@"videoId", @"videoID"]);
        if ([detailID isKindOfClass:NSString.class] && [(NSString *)detailID length] != 0 &&
            videoID.length != 0 && ![detailID isEqualToString:videoID]) {
            continue;
        }
        id channelId = YTKACESkipValue(details, @[@"channelId", @"channelID"]);
        id author = YTKACESkipValue(details, @[@"author", @"ownerChannelName"]);
        id title = YTKACESkipValue(details, @[@"title"]);
        NSString *channelIDValue = [channelId isKindOfClass:NSString.class] ? channelId : @"";
        NSString *authorValue = [author isKindOfClass:NSString.class] ? author : @"";
        NSString *titleValue = [title isKindOfClass:NSString.class] ? title : @"";
        if (channelIDValue.length == 0 && authorValue.length == 0 && titleValue.length == 0) {
            continue;
        }
        return @{
            @"channelId": channelIDValue,
            @"author": authorValue,
            @"title": titleValue
        };
    }
    return nil;
}

static void YTKACESkipActivateInternal(id controller, NSString *videoID, BOOL force) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACESkipActivateInternal(controller, videoID, force);
        });
        return;
    }
    if (!force && videoID.length != 0 &&
        [YTKACESkipLastVideoID isEqualToString:videoID] &&
        YTKACESkipLastController == controller && YTKACESkipGeneration > 0) {
        // YouTube re-activated the same video in the same player: keep the
        // current session so an ad skip is not repeated.
        return;
    }
    YTKACESkipGeneration++;
    const NSInteger generation = YTKACESkipGeneration;
    YTKACESkipLastController = controller;
    YTKACESkipLastVideoID = [videoID copy] ?: @"";
    YTKACESkipDismissToast();
    NSString *identifier = videoID ?: @"";
    if (controller != nil) {
        YTKACEBalnaSkipDidActivate(controller, identifier, generation);
        YTKACERicsSkipDidActivate(controller, identifier, generation);
    }
    if (controller == nil || videoID.length == 0) return;
    const BOOL balnaEnabled = YTKACEFeatureEnabled(YTKACEBalnaSkipEnabledKey);
    const BOOL ricsEnabled = YTKACEFeatureEnabled(YTKACERicsSkipEnabledKey);
    if (!balnaEnabled && !ricsEnabled) return;

    NSDictionary<NSString *, NSString *> *local = YTKACESkipLocalVideoDetails(controller, videoID);
    NSString *localChannelId = local[@"channelId"];
    NSString *localAuthor = local[@"author"];
    NSString *localTitle = local[@"title"];
    if (localChannelId.length != 0 && localAuthor.length != 0 && localTitle.length != 0) {
        YTKACEDebugLog(@"skip", @"activate %@ local channel=%@ author=%@ title=%@",
                       videoID, localChannelId, localAuthor, localTitle);
        YTKACEBalnaSkipChannelResolved(controller, videoID, generation, localChannelId,
                                       nil, localAuthor, localTitle);
        YTKACERicsSkipChannelResolved(controller, videoID, generation, localChannelId,
                                      nil, localAuthor, localTitle);
        return;
    }

    YTKACEDebugLog(@"skip", @"activate %@ balna=%d rics=%d (oembed)",
                   videoID, balnaEnabled, ricsEnabled);
    __weak id weakController = controller;
    YTKACELookupChannelHandle(videoID, ^(NSString *handle, NSString *channel, NSString *title) {
        if (generation != YTKACESkipGeneration) return;
        if (![YTKACESkipLastVideoID isEqualToString:videoID]) return;
        id current = weakController;
        if (current == nil) return;
        NSString *resolvedChannel = channel.length != 0 ? channel : localAuthor;
        NSString *resolvedTitle = title.length != 0 ? title : localTitle;
        NSString *channelID = localChannelId.length != 0 ? localChannelId : nil;
        YTKACEBalnaSkipChannelResolved(current, videoID, generation, channelID,
                                       handle, resolvedChannel, resolvedTitle);
        YTKACERicsSkipChannelResolved(current, videoID, generation, channelID,
                                      handle, resolvedChannel, resolvedTitle);
    });
}

void YTKACESkipVideoActivated(id controller, NSString *videoID) {
    YTKACESkipActivateInternal(controller, videoID, NO);
}

void YTKACESkipVideoTimeChanged(id controller, double time) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACESkipVideoTimeChanged(controller, time);
        });
        return;
    }
    id current = YTKACESkipLastController;
    if (controller == nil || current == nil || current != controller) return;
    YTKACEBalnaSkipTimeChanged(controller, time);
    YTKACERicsSkipTimeChanged(controller, time);
}

static BOOL YTKACESkipIsOwnPreferenceKey(NSString *key) {
    if (key == nil || key.length == 0) return YES;
    if ([key isEqualToString:YTKACEMasterEnabledKey]) return YES;
    return [key isEqualToString:YTKACEBalnaSkipEnabledKey] ||
           [key isEqualToString:YTKACEBalnaSkipSecondsKey] ||
           [key isEqualToString:YTKACERicsSkipEnabledKey] ||
           [key isEqualToString:YTKACERicsIntroFegyvertarsakKey] ||
           [key isEqualToString:YTKACERicsIntroRicsCastKey] ||
           [key isEqualToString:YTKACERicsIntroOtosKey] ||
           [key isEqualToString:YTKACERicsIntroVlogKey];
}

#pragma mark - Player hook wrappers

/*
 * The skip modules attach themselves around whatever implementation is
 * already installed on the player methods. YTKACE's hook registry allows one
 * replacement per selector (SponsorHooks owns these three), so wrapping the
 * current IMP keeps the integration in this folder instead of editing the
 * SponsorBlock files.
 */
static IMP YTKACESkipOriginalDidActivateVideo;
static IMP YTKACESkipOriginalSingleTimeChanged;
static IMP YTKACESkipOriginalMutatedTimeChanged;

static NSString *YTKACESkipVideoIDFromObject(id object) {
    if ([object isKindOfClass:NSString.class]) return (NSString *)object;
    if (object == nil) return nil;
    id value = YTKACESkipValue(object, @[
        @"videoID", @"videoId", @"currentVideoID", @"identifier"
    ]);
    if ([value isKindOfClass:NSString.class] && [(NSString *)value length] != 0) {
        return (NSString *)value;
    }
    id details = YTKACESkipValue(object, @[@"videoDetails"]);
    if (details != nil && details != object) return YTKACESkipVideoIDFromObject(details);
    return nil;
}

static void YTKACESkipTimeChangedFromPlayer(id receiver, double time) {
    double current = 0.0;
    SEL selector = NSSelectorFromString(@"currentVideoMediaTime");
    if ([receiver respondsToSelector:selector]) {
        current = ((double (*)(id, SEL))objc_msgSend)(receiver, selector);
    }
    const double resolved = current > 0.0 ? current : time;
    YTKACESkipVideoTimeChanged(receiver, resolved);
}

static void YTKACESkipDidActivateVideoWrapper(id receiver,
                                              SEL selector,
                                              id playbackController,
                                              id video,
                                              id playbackData) {
    (void)playbackController;
    if (YTKACESkipOriginalDidActivateVideo != NULL) {
        ((void (*)(id, SEL, id, id, id))YTKACESkipOriginalDidActivateVideo)(
            receiver, selector, playbackController, video, playbackData);
    }
    NSString *videoID = YTKACESkipVideoIDFromObject(receiver) ?:
                        YTKACESkipVideoIDFromObject(video) ?:
                        YTKACESkipVideoIDFromObject(playbackData);
    YTKACESkipVideoActivated(receiver, videoID ?: @"");
}

static void YTKACESkipSingleVideoTimeChangedWrapper(id receiver,
                                                    SEL selector,
                                                    id video,
                                                    double time) {
    (void)video;
    if (YTKACESkipOriginalSingleTimeChanged != NULL) {
        ((void (*)(id, SEL, id, double))YTKACESkipOriginalSingleTimeChanged)(
            receiver, selector, video, time);
    }
    YTKACESkipTimeChangedFromPlayer(receiver, time);
}

static void YTKACESkipMutatedVideoTimeChangedWrapper(id receiver,
                                                     SEL selector,
                                                     id video,
                                                     double time) {
    (void)video;
    if (YTKACESkipOriginalMutatedTimeChanged != NULL) {
        ((void (*)(id, SEL, id, double))YTKACESkipOriginalMutatedTimeChanged)(
            receiver, selector, video, time);
    }
    YTKACESkipTimeChangedFromPlayer(receiver, time);
}

static void YTKACESkipInstallMethodWrapper(NSString *className,
                                           NSString *selectorName,
                                           IMP replacement,
                                           IMP *originalStorage) {
    Class cls = NSClassFromString(className);
    if (cls == Nil || replacement == NULL) return;
    SEL selector = NSSelectorFromString(selectorName);
    Method method = class_getInstanceMethod(cls, selector);
    if (method == NULL) return;
    const char *types = method_getTypeEncoding(method);
    IMP original = method_getImplementation(method);
    BOOL added = class_addMethod(cls, selector, replacement, types);
    if (!added) {
        Method direct = class_getInstanceMethod(cls, selector);
        if (direct == NULL) return;
        method_setImplementation(direct, replacement);
    }
    if (original == replacement) original = NULL;
    if (originalStorage != NULL) *originalStorage = original;
}

void YTKACEInstallChannelSkipHooks(void) {
    if (YTKACESkipObserver != nil) return;

    [NSUserDefaults.standardUserDefaults registerDefaults:@{
        YTKACEBalnaSkipEnabledKey: @YES,
        YTKACEBalnaSkipSecondsKey: @5.5,
        YTKACERicsSkipEnabledKey: @YES,
        YTKACERicsIntroFegyvertarsakKey: @7.0,
        YTKACERicsIntroRicsCastKey: @18.0,
        YTKACERicsIntroOtosKey: @16.0,
        YTKACERicsIntroVlogKey: @7.0
    }];

    YTKACESkipInstallMethodWrapper(
        @"YTPlayerViewController",
        @"playbackController:didActivateVideo:withPlaybackData:",
        (IMP)YTKACESkipDidActivateVideoWrapper,
        &YTKACESkipOriginalDidActivateVideo);
    YTKACESkipInstallMethodWrapper(
        @"YTPlayerViewController",
        @"singleVideo:currentVideoTimeDidChange:",
        (IMP)YTKACESkipSingleVideoTimeChangedWrapper,
        &YTKACESkipOriginalSingleTimeChanged);
    YTKACESkipInstallMethodWrapper(
        @"YTPlayerViewController",
        @"potentiallyMutatedSingleVideo:currentVideoTimeDidChange:",
        (IMP)YTKACESkipMutatedVideoTimeChangedWrapper,
        &YTKACESkipOriginalMutatedTimeChanged);

    YTKACESkipObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:YTKACEPreferencesDidChangeNotification
                    object:nil
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *notification) {
        NSString *key = [notification.userInfo[@"key"] isKindOfClass:NSString.class]
            ? notification.userInfo[@"key"] : nil;
        if (!YTKACESkipIsOwnPreferenceKey(key)) return;
        id controller = YTKACESkipLastController;
        NSString *videoID = YTKACESkipLastVideoID;
        if (controller == nil || videoID.length == 0) return;
        YTKACESkipActivateInternal(controller, videoID, YES);
    }];
}
