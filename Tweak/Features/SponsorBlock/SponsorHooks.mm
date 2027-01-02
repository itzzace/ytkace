#import "SponsorClient.h"
#import "SponsorPreferences.h"
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../../UI/Notice.h"
#import "../../Runtime/Localization.h"
#import "../Downloads/DownloadLog.h"
#import "../../UI/Assets.h"
#import "../Interface/AiSList.h"

#import <QuartzCore/QuartzCore.h>
#import <AudioToolbox/AudioToolbox.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <math.h>

static IMP OriginalDidActivateVideo;
static IMP OriginalSingleVideoTimeChanged;
static IMP OriginalMutatedVideoTimeChanged;
static IMP OriginalPlayerBarLayout;
static IMP OriginalMiniplayerBarLayout;

static const void *YTKACESponsorSegmentsAssociation = &YTKACESponsorSegmentsAssociation;
static const void *YTKACESponsorVideoAssociation = &YTKACESponsorVideoAssociation;
static const void *YTKACESponsorSkippedAssociation = &YTKACESponsorSkippedAssociation;
static const void *YTKACESponsorMarkerAssociation = &YTKACESponsorMarkerAssociation;
static const void *YTKACESponsorRenderedSegmentsAssociation = &YTKACESponsorRenderedSegmentsAssociation;
static const void *YTKACESponsorMarkerBoundsAssociation = &YTKACESponsorMarkerBoundsAssociation;
static const void *YTKACESponsorMarkerDurationAssociation = &YTKACESponsorMarkerDurationAssociation;
static __weak id YTKACECurrentSponsorController;
static const void *YTKACESponsorWhitelistedAssociation = &YTKACESponsorWhitelistedAssociation;
static const void *YTKACESponsorHandleAssociation = &YTKACESponsorHandleAssociation;
static NSString * const YTKACESponsorWhitelistKey = @"YTKACE.Preference.SponsorBlock.Whitelist";
static NSHashTable<UIView *> *YTKACESponsorBars;
static BOOL YTKACESponsorTimeUpdatesEnabled;
static BOOL YTKACEPlaybackTimeNotificationsNeeded;
static id YTKACEPlaybackPreferenceObserver;

static void YTKACERefreshPlaybackTimePreferenceState(void) {
    YTKACESponsorTimeUpdatesEnabled =
        YTKACEFeatureEnabled(YTKACESponsorBlockKey);
    YTKACEPlaybackTimeNotificationsNeeded =
        YTKACEFeatureEnabled(@"autoSkipShorts") ||
        YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.LoopDisabled") ||
        YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.LimitEnabled") ||
        YTKACEFeatureEnabled(YTKACESpeedKey) ||
        YTKACEFeatureEnabled(@"YTKACE.Preference.Player.StartRate") ||
        YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.PlaybackRate") ||
        YTKACEFeatureEnabled(YTKACESleepTimerKey) ||
        YTKACEFeatureEnabled(@"YTKACE.Preference.Playback.LocalQueue") ||
        YTKACEFeatureEnabled(@"YTKACE.Preference.Player.ExitFullscreenAtEnd");
}

static void YTKACEPublishPlaybackTime(id receiver, double time) {
    if (!YTKACEPlaybackTimeNotificationsNeeded) return;
    [NSNotificationCenter.defaultCenter
        postNotificationName:@"YTKACEPlaybackTimeDidChange"
        object:receiver
        userInfo:@{@"time": @(time)}];
}

static id YTKACEObjectMessage(id receiver, NSString *selectorName) {
    SEL selector = NSSelectorFromString(selectorName);
    if (receiver == nil || ![receiver respondsToSelector:selector]) {
        return nil;
    }
    return ((id (*)(id, SEL))objc_msgSend)(receiver, selector);
}

static double YTKACEDoubleMessage(id receiver, NSArray<NSString *> *selectorNames) {
    for (NSString *selectorName in selectorNames) {
        SEL selector = NSSelectorFromString(selectorName);
        if ([receiver respondsToSelector:selector]) {
            return ((double (*)(id, SEL))objc_msgSend)(receiver, selector);
        }
    }
    return 0.0;
}

static NSString *YTKACEVideoIDFromObject(id object) {
    if ([object isKindOfClass:NSString.class]) {
        return object;
    }
    for (NSString *selector in @[@"videoID", @"videoId", @"currentVideoID", @"identifier"]) {
        id value = YTKACEObjectMessage(object, selector);
        if ([value isKindOfClass:NSString.class] && [value length] != 0) {
            return value;
        }
    }
    id details = YTKACEObjectMessage(object, @"videoDetails");
    if (details != nil && details != object) {
        return YTKACEVideoIDFromObject(details);
    }
    return nil;
}

static BOOL YTKACESponsorFeedbackEnabled(void) {
    return YTKACEFeatureEnabled(@"YTKACE.Preference.SponsorBlock.AudioFeedback");
}

static NSString *YTKACESponsorCategoryTitle(NSString *category) {
    for (NSDictionary *definition in YTKACESponsorCategoryDefinitions()) {
        if ([definition[@"id"] isEqualToString:category]) return definition[@"title"];
    }
    return YTKACELocalized(@"Sponsor");
}

static NSString *YTKACESponsorSegmentCategory(NSDictionary *segment) {
    return [segment[@"category"] isKindOfClass:NSString.class] ? segment[@"category"] : @"sponsor";
}

static UIViewController *YTKACETopController(void) {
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

static void YTKACESeekToTime(id controller, double time) {
    SEL selector = NSSelectorFromString(@"seekToTime:");
    if ([controller respondsToSelector:selector]) {
        ((void (*)(id, SEL, double))objc_msgSend)(controller, selector, time);
    }
}

static UIVisualEffectView *YTKACESponsorBannerGlass(UIView *banner) {
    for (UIView *subview in banner.subviews) {
        if ([subview isKindOfClass:UIVisualEffectView.class]) return (UIVisualEffectView *)subview;
    }
    return nil;
}

static const void *YTKACESponsorBannerExpired = &YTKACESponsorBannerExpired;

static void YTKACEFadeOutSponsorBanner(UIView *banner) {
    if (banner == nil || banner.superview == nil) return;
    for (UIGestureRecognizer *gesture in banner.gestureRecognizers) {
        if (gesture.state == UIGestureRecognizerStateBegan || gesture.state == UIGestureRecognizerStateChanged) {
            objc_setAssociatedObject(banner, YTKACESponsorBannerExpired, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return;
        }
    }
    UIVisualEffectView *glass = YTKACESponsorBannerGlass(banner);
    [UIView animateWithDuration:0.25 delay:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveEaseIn
                     animations:^{
        banner.alpha = 0.0;
        banner.transform = CGAffineTransformScale(banner.transform, 0.96, 0.96);
        glass.effect = nil;
    } completion:^(__unused BOOL finished) {
        [banner removeFromSuperview];
    }];
}

static void YTKACEFadeInSponsorBanner(UIView *banner) {
    UIVisualEffectView *glass = YTKACESponsorBannerGlass(banner);
    UIVisualEffect *effect = glass.effect;
    [banner.superview layoutIfNeeded];
    banner.alpha = 0.0;
    banner.transform = CGAffineTransformMakeScale(0.96, 0.96);
    glass.effect = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        [UIView animateWithDuration:0.3 delay:0.0
                            options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            banner.alpha = 1.0;
            banner.transform = CGAffineTransformIdentity;
            glass.effect = effect;
        } completion:nil];
    });
}

@interface YTKACESponsorBannerSwipe : NSObject
+ (instancetype)shared;
- (void)panned:(UIPanGestureRecognizer *)pan;
@end

@implementation YTKACESponsorBannerSwipe
+ (instancetype)shared {
    static YTKACESponsorBannerSwipe *shared;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ shared = [YTKACESponsorBannerSwipe new]; });
    return shared;
}
- (void)panned:(UIPanGestureRecognizer *)pan {
    UIView *banner = pan.view;
    CGPoint move = [pan translationInView:banner.superview];
    CGFloat dx = move.x;
    CGFloat dy = MAX(move.y, 0.0);
    if (pan.state == UIGestureRecognizerStateBegan || pan.state == UIGestureRecognizerStateChanged) {
        CGFloat distance = MAX(fabs(dx), dy);
        banner.transform = CGAffineTransformMakeTranslation(dx, dy);
        banner.alpha = MAX(0.2, 1.0 - distance / 160.0);
        return;
    }
    if (pan.state != UIGestureRecognizerStateEnded && pan.state != UIGestureRecognizerStateCancelled) return;
    CGPoint velocity = [pan velocityInView:banner.superview];
    BOOL sideways = fabs(dx) > 70.0 || fabs(velocity.x) > 600.0;
    BOOL down = dy > 30.0 || velocity.y > 400.0;
    if (pan.state == UIGestureRecognizerStateEnded && (sideways || down)) {
        CGAffineTransform away = sideways
            ? CGAffineTransformMakeTranslation((dx < 0 ? -1.0 : 1.0) * banner.superview.bounds.size.width, dy)
            : CGAffineTransformMakeTranslation(dx, dy + 120.0);
        banner.userInteractionEnabled = NO;
        [UIView animateWithDuration:0.22 delay:0.0 options:UIViewAnimationOptionCurveEaseOut animations:^{
            banner.transform = away;
            banner.alpha = 0.0;
        } completion:^(__unused BOOL finished) {
            [banner removeFromSuperview];
        }];
        return;
    }
    if ([objc_getAssociatedObject(banner, YTKACESponsorBannerExpired) boolValue]) {
        YTKACEFadeOutSponsorBanner(banner);
        return;
    }
    [UIView animateWithDuration:0.35 delay:0.0 usingSpringWithDamping:0.75 initialSpringVelocity:0.0
                        options:UIViewAnimationOptionAllowUserInteraction animations:^{
        banner.transform = CGAffineTransformIdentity;
        banner.alpha = 1.0;
    } completion:nil];
}
@end

static void YTKACEAddSponsorBannerSwipe(UIView *banner) {
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
        initWithTarget:YTKACESponsorBannerSwipe.shared action:@selector(panned:)];
    pan.cancelsTouchesInView = YES;
    [banner addGestureRecognizer:pan];
}

// Premium Style: YouTube Premium's Jump ahead pill and skip animation, inside the watch player.
static __weak UIView *YTKACESponsorPill;
static __weak UIView *YTKACESponsorJumpScrim;
// The segment the Jump ahead pill is for, nil for the Unskip one.
static NSDictionary *YTKACESponsorPillSegment;

// Not feed previews or Shorts.
static BOOL YTKACESponsorInWatchPlayer(id controller) {
    UIViewController *player = [controller isKindOfClass:UIViewController.class] ? controller : nil;
    for (UIViewController *parent = player.parentViewController; parent != nil; parent = parent.parentViewController) {
        if ([NSStringFromClass(parent.class) hasPrefix:@"YTWatch"]) return YES;
    }
    return NO;
}

// The view to draw in, or nil where the regular notice should show instead (PiP, miniplayer...).
static UIView *YTKACEPremiumSkipHost(id controller) {
    if (!YTKACEFeatureEnabled(@"YTKACE.Preference.SponsorBlock.PremiumStyle") ||
        !YTKACESponsorInWatchPlayer(controller)) return nil;
    UIView *host = ((UIViewController *)controller).view;
    return host.window != nil && CGRectGetWidth(host.bounds) >= 240.0 ? host : nil;
}

// Lowest the pill can go over what shows in YouTube's player bar: 8pt over the line, 14pt over the
// times and buttons, as YouTube spaces it.
static void YTKACESponsorBarTop(UIView *view, UIView *host, CGFloat *top) {
    if (view.hidden || view.alpha < 0.05) return;
    CGRect frame = [view convertRect:view.bounds toView:host];
    CGFloat height = CGRectGetHeight(frame);
    BOOL item = [view isKindOfClass:UIControl.class] || [view isKindOfClass:UIImageView.class] ||
        ([view isKindOfClass:UILabel.class] && ((UILabel *)view).text.length != 0);
    BOOL line = !item && height <= 16.0 && CGRectGetWidth(frame) > CGRectGetWidth(host.bounds) * 0.5;
    // Other views are touch areas or containers, not something you see.
    if (height > 0.5 && height <= 60.0 && (item || line)) {
        *top = MIN(*top, CGRectGetMinY(frame) - (line ? 8.0 : 14.0));
    }
    for (UIView *subview in view.subviews) YTKACESponsorBarTop(subview, host, top);
}

static BOOL YTKACETrackGeometry(UIView *target, CGFloat *thickness, CGFloat *offset);

// Like Premium: in the corner, and above the player bar whenever there is one.
static CGFloat YTKACESponsorPillInset(UIView *host) {
    CGFloat top = CGFLOAT_MAX;
    for (UIView *bar in YTKACESponsorBars) {
        BOOL shown = [bar isDescendantOfView:host];
        for (UIView *view = bar.superview; shown && view != host; view = view.superview) {
            shown = !view.hidden && view.alpha >= 0.05;
        }
        if (!shown) continue;
        CGFloat barTop = CGFLOAT_MAX, thickness = 0.0, line = 0.0;
        YTKACESponsorBarTop(bar, host, &barTop);
        // The times and buttons sit within 56pt of the line; an invisible view higher up doesn't count.
        if (YTKACETrackGeometry(bar, &thickness, &line)) {
            barTop = MAX(barTop, [bar convertPoint:CGPointMake(0.0, line) toView:host].y - 70.0);
        }
        top = MIN(top, barTop);
    }
    CGFloat inset = CGRectGetMaxY(host.safeAreaLayoutGuide.layoutFrame) - top;
    return MAX(12.0, MIN(inset, CGRectGetHeight(host.bounds) * 0.6));
}

static BOOL YTKACESponsorFineScrubbing(UIView *host) {
    SEL active = NSSelectorFromString(@"isFineScrubberActive");
    for (UIView *bar in YTKACESponsorBars) {
        if (![bar isDescendantOfView:host]) continue;
        for (UIResponder *responder = bar; responder != nil; responder = responder.nextResponder) {
            if ([responder respondsToSelector:active]) return ((BOOL (*)(id, SEL))objc_msgSend)(responder, active);
        }
    }
    return NO;
}

// YouTube moves and fades its bar after it says the controls changed, and again on rotation, so
// the pill follows what is on screen for the few seconds it shows.
static void YTKACEFollowPlayerBar(UIView *pill, NSLayoutConstraint *bottom) {
    __weak UIView *weakPill = pill;
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *follow) {
        UIView *host = weakPill.superview;
        if (host == nil) {
            [follow invalidate];
            return;
        }
        weakPill.hidden = YTKACESponsorFineScrubbing(host) || CGRectGetWidth(host.bounds) < 240.0;
        CGFloat inset = YTKACESponsorPillInset(host);
        if (fabs(bottom.constant + inset) < 0.5) return;
        bottom.constant = -inset;
        [UIView animateWithDuration:0.2 delay:0.0
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:^{ [host layoutIfNeeded]; } completion:nil];
    }];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
}

// Each call gives the pill on screen its full time again.
static void YTKACEKeepSponsorPill(NSTimeInterval duration) {
    static NSUInteger latest;
    NSUInteger current = ++latest;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(duration * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{ if (current == latest) YTKACEFadeOutSponsorBanner(YTKACESponsorPill); });
}

static void YTKACEShowSponsorPill(UIView *host, NSString *title, NSString *symbol,
                                  NSTimeInterval duration, dispatch_block_t action) {
    YTKACEFadeOutSponsorBanner(YTKACESponsorPill);
    UIButtonConfiguration *look = UIButtonConfiguration.filledButtonConfiguration;
    look.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    look.baseBackgroundColor = UIColor.whiteColor;
    look.baseForegroundColor = UIColor.blackColor;
    look.contentInsets = NSDirectionalEdgeInsetsMake(0.0, 12.0, 0.0, 14.0);
    look.titleLineBreakMode = NSLineBreakByTruncatingTail;
    look.attributedTitle = [[NSAttributedString alloc] initWithString:title attributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium]
    }];
    look.image = [UIImage systemImageNamed:symbol
        withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:10.0]];
    look.imagePadding = 7.0;
    UIButton *pill = [UIButton buttonWithConfiguration:look
        primaryAction:[UIAction actionWithHandler:^(UIAction *sent) {
            YTKACEFadeOutSponsorBanner(sent.sender);
            action();
        }]];
    pill.translatesAutoresizingMaskIntoConstraints = NO;
    [host addSubview:pill];
    UILayoutGuide *safe = host.safeAreaLayoutGuide;
    NSLayoutConstraint *bottom = [pill.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor
                                                                   constant:-YTKACESponsorPillInset(host)];
    [NSLayoutConstraint activateConstraints:@[
        bottom,
        [pill.rightAnchor constraintEqualToAnchor:safe.rightAnchor constant:-12.0],
        [pill.leftAnchor constraintGreaterThanOrEqualToAnchor:safe.leftAnchor constant:12.0],
        [pill.heightAnchor constraintEqualToConstant:32.0]
    ]];
    YTKACESponsorPill = pill;
    YTKACESponsorPillSegment = nil;
    YTKACEAddSponsorBannerSwipe(pill);
    YTKACEFadeInSponsorBanner(pill);
    YTKACEFollowPlayerBar(pill, bottom);
    YTKACEKeepSponsorPill(duration);
}

// Dims the video for a moment with the two arrows running and what was skipped under them.
static void YTKACEFlashSponsorJump(UIView *host, NSString *category) {
    [YTKACESponsorJumpScrim removeFromSuperview];
    UIView *scrim = [[UIView alloc] initWithFrame:host.bounds];
    scrim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    scrim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.8];
    scrim.userInteractionEnabled = NO;
    scrim.alpha = 0.0;

    UIStackView *arrows = [UIStackView new];
    for (NSInteger index = 0; index < 2; index++) {
        UIImageView *arrow = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"play.fill"
            withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:18.0]]];
        arrow.tintColor = UIColor.whiteColor;
        [arrows addArrangedSubview:arrow];
    }
    UIImageView *badge = [[UIImageView alloc]
        initWithImage:[YTKACEAssetImage(@"sponsorblock_shield_template", @"forward.end")
            imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
    badge.tintColor = YTKACESponsorCategoryColor(category);
    badge.contentMode = UIViewContentModeScaleAspectFit;
    UILabel *label = [UILabel new];
    label.text = [NSString stringWithFormat:@"%@ %@", YTKACESponsorCategoryTitle(category),
                  YTKACELocalized(@"segment skipped")];
    label.textColor = UIColor.whiteColor;
    label.font = [UIFont systemFontOfSize:14.0];
    UIStackView *caption = [[UIStackView alloc] initWithArrangedSubviews:@[badge, label]];
    caption.alignment = UIStackViewAlignmentCenter;
    caption.spacing = 6.0;
    UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:@[arrows, caption]];
    content.axis = UILayoutConstraintAxisVertical;
    content.alignment = UIStackViewAlignmentCenter;
    content.spacing = 10.0;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [scrim addSubview:content];
    [host addSubview:scrim];
    [NSLayoutConstraint activateConstraints:@[
        [badge.widthAnchor constraintEqualToConstant:16.0],
        [badge.heightAnchor constraintEqualToConstant:16.0],
        [content.centerXAnchor constraintEqualToAnchor:scrim.centerXAnchor],
        [content.centerYAnchor constraintEqualToAnchor:scrim.centerYAnchor],
        [content.widthAnchor constraintLessThanOrEqualToAnchor:scrim.widthAnchor constant:-24.0]
    ]];
    YTKACESponsorJumpScrim = scrim;
    [arrows.arrangedSubviews enumerateObjectsUsingBlock:^(UIView *arrow, NSUInteger index, __unused BOOL *stop) {
        CAKeyframeAnimation *pulse = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
        pulse.values = @[@0.35, @1.0, @0.35];
        pulse.duration = 0.6;
        pulse.repeatCount = 2.0;
        pulse.beginTime = CACurrentMediaTime() + index * 0.2;
        pulse.fillMode = kCAFillModeBackwards;
        [arrow.layer addAnimation:pulse forKey:@"pulse"];
    }];
    [UIView animateWithDuration:0.15 animations:^{ scrim.alpha = 1.0; } completion:^(__unused BOOL shown) {
        [UIView animateWithDuration:0.4 delay:0.7 options:UIViewAnimationOptionCurveEaseIn
                         animations:^{ scrim.alpha = 0.0; }
                         completion:^(__unused BOOL finished) { [scrim removeFromSuperview]; }];
    }];
}

@interface YTKACESponsorUndoTarget : NSObject
+ (instancetype)sharedTarget;
@property(nonatomic, weak) id controller;
@property(nonatomic, assign) double startTime;
@property(nonatomic, weak) UIView *banner;
- (void)unskip;
@end

@implementation YTKACESponsorUndoTarget
+ (instancetype)sharedTarget {
    static YTKACESponsorUndoTarget *target;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ target = [YTKACESponsorUndoTarget new]; });
    return target;
}
- (void)unskip {
    id controller = self.controller;
    if (controller != nil) {
        YTKACESeekToTime(controller, self.startTime);
    }
    YTKACEFadeOutSponsorBanner(self.banner);
}
@end

static void YTKACEShowSponsorSkippedHUD(id controller, double start, NSString *category, BOOL jumped) {
    NSInteger notificationMode = YTKACESponsorNotificationMode();
    if (notificationMode == 2) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *host = YTKACEPremiumSkipHost(controller);
        // Like Premium, only a tap on Jump ahead dims the video. Text Only keeps the regular notice.
        if (host != nil && jumped) {
            YTKACEFlashSponsorJump(host, category);
            return;
        }
        if (host != nil && notificationMode == 0) {
            __weak id weakController = controller;
            YTKACEShowSponsorPill(host, YTKACELocalized(@"Unskip"), @"backward.fill",
                                  YTKACESponsorUnskipAlertDuration(), ^{
                YTKACESeekToTime(weakController, start);
            });
            return;
        }
        UIViewController *presenter = YTKACETopController();
        if (presenter.view.window == nil) {
            return;
        }
        YTKACESponsorUndoTarget *target = YTKACESponsorUndoTarget.sharedTarget;
        YTKACEFadeOutSponsorBanner(target.banner);
        UIView *banner = [UIView new];
        banner.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.94];
        banner.layer.cornerRadius = 12.0;
        banner.translatesAutoresizingMaskIntoConstraints = NO;
        UILabel *label = [UILabel new];
        label.text = [NSString stringWithFormat:@"%@ %@",
                      YTKACESponsorCategoryTitle(category),
                      YTKACELocalized(@"segment skipped")];
        label.textColor = UIColor.whiteColor;
        label.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
        UIButton *undo = [UIButton buttonWithType:UIButtonTypeSystem];
        [undo setTitle:YTKACELocalized(@"Unskip") forState:UIControlStateNormal];
        [undo setTitleColor:YTKACEAccentColor() forState:UIControlStateNormal];
        undo.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
        [undo addTarget:target action:@selector(unskip)
            forControlEvents:UIControlEventTouchUpInside];
        NSArray *views = notificationMode == 0 ? @[label, undo] : @[label];
        UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:views];
        content.axis = UILayoutConstraintAxisHorizontal;
        content.alignment = UIStackViewAlignmentCenter;
        content.spacing = 18.0;
        content.translatesAutoresizingMaskIntoConstraints = NO;
        [banner addSubview:content];
        YTKACEApplyGlassBackground(banner, YES);
        [presenter.view addSubview:banner];
        UILayoutGuide *safe = presenter.view.safeAreaLayoutGuide;
        [NSLayoutConstraint activateConstraints:@[
            [banner.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
            [banner.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-54.0],
            [banner.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-28.0],
            [content.topAnchor constraintEqualToAnchor:banner.topAnchor constant:11.0],
            [content.leadingAnchor constraintEqualToAnchor:banner.leadingAnchor constant:16.0],
            [content.trailingAnchor constraintEqualToAnchor:banner.trailingAnchor constant:-12.0],
            [content.bottomAnchor constraintEqualToAnchor:banner.bottomAnchor constant:-11.0]
        ]];
        target.controller = controller;
        target.startTime = start;
        target.banner = banner;
        YTKACEAddSponsorBannerSwipe(banner);
        YTKACEFadeInSponsorBanner(banner);
        NSTimeInterval duration = notificationMode == 0
            ? YTKACESponsorUnskipAlertDuration()
            : YTKACESponsorSkipAlertDuration();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(duration * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
                if (target.banner == banner) {
                    YTKACEFadeOutSponsorBanner(banner);
                }
            });
    });
}

static void YTKACEPerformSponsorSkip(id controller, double start, double end,
                                     NSString *category, BOOL jumped) {
    YTKACESeekToTime(controller, end);
    YTKACEShowSponsorSkippedHUD(controller, start, category, jumped);
    if (YTKACESponsorFeedbackEnabled()) {
        AudioServicesPlaySystemSound(1057);
        UINotificationFeedbackGenerator *feedback =
            [UINotificationFeedbackGenerator new];
        [feedback notificationOccurred:UINotificationFeedbackTypeSuccess];
    }
}

@interface YTKACESponsorSkipTarget : NSObject
+ (instancetype)sharedTarget;
@property(nonatomic, weak) id controller;
@property(nonatomic, assign) double startTime;
@property(nonatomic, assign) double endTime;
@property(nonatomic, copy) NSString *category;
@property(nonatomic, weak) UIView *banner;
- (void)skip;
@end

@implementation YTKACESponsorSkipTarget
+ (instancetype)sharedTarget {
    static YTKACESponsorSkipTarget *target;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ target = [YTKACESponsorSkipTarget new]; });
    return target;
}
- (void)skip {
    id controller = self.controller;
    [self.banner removeFromSuperview];
    if (controller != nil) {
        YTKACEPerformSponsorSkip(controller, self.startTime, self.endTime, self.category, NO);
    }
}
@end

static void YTKACEAskToSkipSponsor(id controller, NSDictionary *segment) {
    double start = [segment[@"start"] doubleValue];
    double end = [segment[@"end"] doubleValue];
    NSString *category = YTKACESponsorSegmentCategory(segment);
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *host = YTKACEPremiumSkipHost(controller);
        if (host != nil) {
            UIView *shown = YTKACESponsorPill;
            if (shown.superview == host && shown.alpha > 0.5 && YTKACESponsorPillSegment == segment) {
                YTKACEKeepSponsorPill(YTKACESponsorSkipAlertDuration());
                return;
            }
            __weak id weakController = controller;
            YTKACEShowSponsorPill(host, YTKACELocalized(@"Jump ahead"), @"forward.fill",
                                  YTKACESponsorSkipAlertDuration(), ^{
                id player = weakController;
                if (player != nil) YTKACEPerformSponsorSkip(player, start, end, category, YES);
            });
            YTKACESponsorPillSegment = segment;
            return;
        }
        UIViewController *presenter = YTKACETopController();
        if (presenter.view.window == nil) {
            return;
        }
        YTKACESponsorSkipTarget *target = YTKACESponsorSkipTarget.sharedTarget;
        YTKACEFadeOutSponsorBanner(target.banner);
        UIView *banner = [UIView new];
        banner.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.94];
        banner.layer.cornerRadius = 12.0;
        banner.translatesAutoresizingMaskIntoConstraints = NO;
        UILabel *label = [UILabel new];
        label.text = [NSString stringWithFormat:@"%@ segment detected",
                      YTKACESponsorCategoryTitle(category)];
        label.textColor = UIColor.whiteColor;
        label.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
        UIButton *skip = [UIButton buttonWithType:UIButtonTypeSystem];
        [skip setTitle:YTKACELocalized(@"Skip") forState:UIControlStateNormal];
        [skip setTitleColor:YTKACEAccentColor() forState:UIControlStateNormal];
        skip.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
        [skip addTarget:target action:@selector(skip)
            forControlEvents:UIControlEventTouchUpInside];
        UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:@[
            label, skip
        ]];
        content.axis = UILayoutConstraintAxisHorizontal;
        content.alignment = UIStackViewAlignmentCenter;
        content.spacing = 18.0;
        content.translatesAutoresizingMaskIntoConstraints = NO;
        [banner addSubview:content];
        YTKACEApplyGlassBackground(banner, YES);
        [presenter.view addSubview:banner];
        UILayoutGuide *safe = presenter.view.safeAreaLayoutGuide;
        [NSLayoutConstraint activateConstraints:@[
            [banner.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
            [banner.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-54.0],
            [banner.widthAnchor constraintLessThanOrEqualToAnchor:safe.widthAnchor constant:-28.0],
            [content.topAnchor constraintEqualToAnchor:banner.topAnchor constant:11.0],
            [content.leadingAnchor constraintEqualToAnchor:banner.leadingAnchor constant:16.0],
            [content.trailingAnchor constraintEqualToAnchor:banner.trailingAnchor constant:-12.0],
            [content.bottomAnchor constraintEqualToAnchor:banner.bottomAnchor constant:-11.0]
        ]];
        target.controller = controller;
        target.startTime = start;
        target.endTime = end;
        target.category = category;
        target.banner = banner;
        YTKACEAddSponsorBannerSwipe(banner);
        YTKACEFadeInSponsorBanner(banner);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(YTKACESponsorSkipAlertDuration() * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
                if (target.banner == banner) {
                    YTKACEFadeOutSponsorBanner(banner);
                }
            });
    });
}

static const void *YTKACESponsorMutedAssociation = &YTKACESponsorMutedAssociation;

// Mute instead of skip: the video is silent while inside a segment set to
// Mute, or one the community marked as mute, and comes back after it.
static void YTKACEApplySponsorMute(id controller, double time, NSArray *segments) {
    BOOL inside = NO;
    for (NSDictionary *segment in segments) {
        NSString *category = [segment[@"category"] isKindOfClass:NSString.class] ? segment[@"category"] : @"sponsor";
        NSInteger behavior = YTKACESponsorCategoryBehavior(category);
        if (behavior == 2 || behavior == 3) continue;
        BOOL mute = behavior == 4 || [segment[@"action"] isEqual:@"mute"];
        if (!mute) continue;
        if (time >= [segment[@"start"] doubleValue] && time < [segment[@"end"] doubleValue]) {
            inside = YES;
            break;
        }
    }
    BOOL muted = [objc_getAssociatedObject(controller, YTKACESponsorMutedAssociation) boolValue];
    if (inside == muted) return;
    SEL setter = NSSelectorFromString(@"setMuted:");
    if (![controller respondsToSelector:setter]) return;
    ((void (*)(id, SEL, BOOL))objc_msgSend)(controller, setter, inside);
    id video = [controller respondsToSelector:NSSelectorFromString(@"activeVideo")]
        ? [controller valueForKey:@"activeVideo"] : nil;
    if ([video respondsToSelector:setter]) ((void (*)(id, SEL, BOOL))objc_msgSend)(video, setter, inside);
    objc_setAssociatedObject(controller, YTKACESponsorMutedAssociation, inside ? @YES : nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    YTKACEDebugLog(@"sponsor", @"%@ at %.1f", inside ? @"muted" : @"unmuted", time);
}

// Full Video Label: a notice when the whole video is one category (an ad,
// exclusive access...). Only for the watch player, not feed previews.
static void YTKACEShowFullVideoLabel(id controller, NSArray *segments) {
    if (!YTKACEFeatureEnabled(@"YTKACE.Preference.SponsorBlock.FullVideoLabel")) return;
    if (!YTKACESponsorInWatchPlayer(controller)) return;
    for (NSDictionary *segment in segments) {
        if (![segment[@"action"] isEqual:@"full"]) continue;
        NSString *title = segment[@"category"];
        for (NSDictionary *definition in YTKACESponsorCategoryDefinitions()) {
            if ([definition[@"id"] isEqualToString:title]) title = definition[@"title"];
        }
        YTKACEShowNotice([NSString stringWithFormat:@"%@: %@", YTKACELocalized(@"Whole video"), title]);
        return;
    }
}

// Skipped or asked about, not muted or only marked; segments under the minimum just play.
static BOOL YTKACESponsorSegmentSkips(NSDictionary *segment) {
    NSInteger behavior = YTKACESponsorCategoryBehavior(YTKACESponsorSegmentCategory(segment));
    return (behavior == 0 || behavior == 1) && [segment[@"action"] ?: @"skip" isEqualToString:@"skip"] &&
        [segment[@"end"] doubleValue] - [segment[@"start"] doubleValue] >= YTKACESponsorMinimumSegmentLength();
}

static void YTKACEEvaluateSponsorTime(id controller, double time) {
    if (!YTKACESponsorBlockEnabled()) {
        return;
    }
    if ([objc_getAssociatedObject(controller, YTKACESponsorWhitelistedAssociation) boolValue]) {
        return;
    }
    YTKACEApplySponsorMute(controller,
                           time,
                           objc_getAssociatedObject(controller, YTKACESponsorSegmentsAssociation));

    NSArray<NSDictionary<NSString *, id> *> *segments =
        objc_getAssociatedObject(controller, YTKACESponsorSegmentsAssociation);
    NSMutableSet<NSNumber *> *skipped =
        objc_getAssociatedObject(controller, YTKACESponsorSkippedAssociation);
    if (skipped == nil) {
        skipped = [NSMutableSet set];
        objc_setAssociatedObject(controller,
                                 YTKACESponsorSkippedAssociation,
                                 skipped,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    NSDictionary *asked = YTKACESponsorPillSegment;
    if (asked != nil && [segments containsObject:asked] &&
        (time < [asked[@"start"] doubleValue] - 1.0 || time >= [asked[@"end"] doubleValue])) {
        YTKACESponsorPillSegment = nil;
        YTKACEFadeOutSponsorBanner(YTKACESponsorPill);
    }
    [segments enumerateObjectsUsingBlock:
        ^(NSDictionary<NSString *, id> *segment, NSUInteger index, BOOL *stop) {
            double start = [segment[@"start"] doubleValue];
            double end = [segment[@"end"] doubleValue];
            if (!YTKACESponsorSegmentSkips(segment)) return;
            NSString *category = YTKACESponsorSegmentCategory(segment);
            NSNumber *token = @(index);
            if (time < start - 1.0) {
                [skipped removeObject:token];
            }
            if (time >= start && time < end - 0.25 && ![skipped containsObject:token]) {
                [skipped addObject:token];
                if (YTKACESponsorCategoryBehavior(category) == 1) {
                    YTKACEAskToSkipSponsor(controller, segment);
                } else {
                    YTKACEPerformSponsorSkip(controller, start, end, category, NO);
                }
                *stop = YES;
            }
        }];
}

static __weak id YTKACELastPlayerController;

// Double tap forward, or hold to speed up: Premium offers Jump ahead on both. Inside a segment the
// pill comes back, also in one that was unskipped; a segment not reached yet is left to the check above.
void YTKACESponsorMovedForward(double time) {
    id controller = YTKACELastPlayerController;
    if (!YTKACESponsorBlockEnabled() || YTKACEPremiumSkipHost(controller) == nil ||
        [objc_getAssociatedObject(controller, YTKACESponsorWhitelistedAssociation) boolValue]) return;
    NSSet *handled = objc_getAssociatedObject(controller, YTKACESponsorSkippedAssociation);
    [YTKACESponsorActiveSegments() enumerateObjectsUsingBlock:^(NSDictionary *segment, NSUInteger index, BOOL *stop) {
        if (time < [segment[@"start"] doubleValue] || time >= [segment[@"end"] doubleValue] - 0.25 ||
            ![handled containsObject:@(index)] || !YTKACESponsorSegmentSkips(segment)) return;
        *stop = YES;
        YTKACEAskToSkipSponsor(controller, segment);
    }];
}

static IMP OriginalDoubleTapDidSeek;
static void YTKACEDoubleTapDidSeek(id receiver, SEL selector, id tapController, double time,
                                   double before, double after, int source) {
    BOOL forward = time > YTKACESponsorActiveTime();
    if (OriginalDoubleTapDidSeek != NULL) {
        ((void (*)(id, SEL, id, double, double, double, int))OriginalDoubleTapDidSeek)(
            receiver, selector, tapController, time, before, after, source);
    }
    if (forward) YTKACESponsorMovedForward(time);
}

// YTKACE's own PiP is another player. It skips with the segments of the YouTube player it took
// over from. A nil seeker means PiP just started: forget earlier skips.
void YTKACESponsorEvaluatePiP(id seeker, id source, double time) {
    static __weak id last;
    if (seeker == nil) {
        if (last != nil) objc_setAssociatedObject(last, YTKACESponsorSkippedAssociation, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    last = seeker;
    if (objc_getAssociatedObject(source, YTKACESponsorSegmentsAssociation) == nil) source = YTKACELastPlayerController;
    objc_setAssociatedObject(seeker, YTKACESponsorSegmentsAssociation,
                             objc_getAssociatedObject(source, YTKACESponsorSegmentsAssociation), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(seeker, YTKACESponsorWhitelistedAssociation,
                             objc_getAssociatedObject(source, YTKACESponsorWhitelistedAssociation), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    YTKACEEvaluateSponsorTime(seeker, time);
}

id YTKACESponsorActiveController(void) {
    return YTKACELastPlayerController;
}

NSString *YTKACESponsorActiveVideoID(void) {
    return objc_getAssociatedObject(YTKACELastPlayerController, YTKACESponsorVideoAssociation);
}

NSArray *YTKACESponsorActiveSegments(void) {
    id segments = objc_getAssociatedObject(YTKACELastPlayerController, YTKACESponsorSegmentsAssociation);
    return [segments isKindOfClass:NSArray.class] ? segments : @[];
}

double YTKACESponsorActiveTime(void) {
    return YTKACEDoubleMessage(YTKACELastPlayerController, @[@"currentVideoMediaTime"]);
}

double YTKACESponsorActiveDuration(void) {
    return YTKACEDoubleMessage(YTKACELastPlayerController, @[@"currentVideoTotalMediaTime",
                                                            @"currentVideoDuration", @"totalMediaTime"]);
}

void YTKACESponsorSeekActive(double time) {
    YTKACESeekToTime(YTKACELastPlayerController, time);
}

NSString *YTKACESponsorActiveHandle(void) {
    return objc_getAssociatedObject(YTKACELastPlayerController, YTKACESponsorHandleAssociation);
}

void YTKACESponsorSetActiveHandle(NSString *handle) {
    id controller = YTKACELastPlayerController;
    if (controller == nil || handle.length == 0) return;
    objc_setAssociatedObject(controller, YTKACESponsorHandleAssociation, handle, OBJC_ASSOCIATION_COPY_NONATOMIC);
    NSArray *whitelist = [NSUserDefaults.standardUserDefaults arrayForKey:YTKACESponsorWhitelistKey];
    objc_setAssociatedObject(controller, YTKACESponsorWhitelistedAssociation,
                             @([whitelist containsObject:handle.lowercaseString]), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void YTKACEPauseYouTubePlayer(void) {
    id controller = YTKACELastPlayerController;
    SEL pause = NSSelectorFromString(@"pause");
    if ([controller respondsToSelector:pause]) {
        ((void (*)(id, SEL))objc_msgSend)(controller, pause);
    }
}

static void YTKACEDidActivateVideo(id receiver,
                                   SEL selector,
                                   id playbackController,
                                   id video,
                                   id playbackData) {
    if (OriginalDidActivateVideo != NULL) {
        ((void (*)(id, SEL, id, id, id))OriginalDidActivateVideo)(
            receiver, selector, playbackController, video, playbackData
        );
    }

    YTKACEOpenPausedVideoActivated(receiver);
    YTKACECaptionsVideoActivated(receiver);
    YTKACEFullscreenVideoActivated(receiver);
    YTKACELoopVideoActivated(receiver);
    YTKACELastPlayerController = receiver;
    // The pill is about the video before: a tap would seek in this one.
    if ([receiver isKindOfClass:UIViewController.class] &&
        YTKACESponsorPill.superview == ((UIViewController *)receiver).viewIfLoaded) {
        YTKACESponsorPillSegment = nil;
        YTKACEFadeOutSponsorBanner(YTKACESponsorPill);
    }

    if (!YTKACESponsorBlockEnabled()) {
        objc_setAssociatedObject(receiver,
                                 YTKACESponsorSegmentsAssociation,
                                 nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }

    NSString *videoID =
        YTKACEVideoIDFromObject(receiver) ?:
        YTKACEVideoIDFromObject(video) ?:
        YTKACEVideoIDFromObject(playbackData);
    if (videoID.length == 0) {
        return;
    }

    objc_setAssociatedObject(receiver,
                             YTKACESponsorVideoAssociation,
                             videoID,
                             OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(receiver,
                             YTKACESponsorSegmentsAssociation,
                             @[],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(receiver,
                             YTKACESponsorSkippedAssociation,
                             [NSMutableSet set],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    YTKACECurrentSponsorController = receiver;
    objc_setAssociatedObject(receiver, YTKACESponsorWhitelistedAssociation, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(receiver, YTKACESponsorHandleAssociation, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
    NSArray *whitelist = [NSUserDefaults.standardUserDefaults arrayForKey:YTKACESponsorWhitelistKey];
    if (whitelist.count != 0) {
        __weak id weakController = receiver;
        YTKACELookupChannelHandle(videoID, ^(NSString *handle, __unused NSString *channel, __unused NSString *title) {
            id strongController = weakController;
            NSString *current = objc_getAssociatedObject(strongController, YTKACESponsorVideoAssociation);
            if (strongController == nil || ![current isEqualToString:videoID] || handle.length == 0) return;
            objc_setAssociatedObject(strongController, YTKACESponsorHandleAssociation, handle,
                                     OBJC_ASSOCIATION_COPY_NONATOMIC);
            BOOL listed = [whitelist containsObject:handle.lowercaseString];
            objc_setAssociatedObject(strongController, YTKACESponsorWhitelistedAssociation, @(listed),
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            YTKACEDebugLog(@"sponsor", @"whitelist check %@ listed=%d", handle, listed);
        });
    }

    __weak id weakReceiver = receiver;
    [YTKACESponsorClient.sharedClient segmentsForVideoID:videoID
                                             completion:^(NSArray *segments) {
        id strongReceiver = weakReceiver;
        NSString *current =
            objc_getAssociatedObject(strongReceiver, YTKACESponsorVideoAssociation);
        if (strongReceiver == nil || ![current isEqualToString:videoID]) {
            return;
        }
        objc_setAssociatedObject(strongReceiver,
                                 YTKACESponsorSegmentsAssociation,
                                 segments,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        YTKACEShowFullVideoLabel(strongReceiver, segments);
        for (UIView *bar in YTKACESponsorBars.allObjects) {
            [bar setNeedsLayout];
            [bar layoutIfNeeded];
        }
    }];
}

static void YTKACESingleVideoTimeChanged(id receiver,
                                         SEL selector,
                                         id video,
                                         double time) {
    if (OriginalSingleVideoTimeChanged != NULL) {
        ((void (*)(id, SEL, id, double))OriginalSingleVideoTimeChanged)(
            receiver, selector, video, time
        );
    }
    double current = YTKACEDoubleMessage(receiver, @[@"currentVideoMediaTime"]);
    double resolved = current > 0.0 ? current : time;
    if (YTKACESponsorTimeUpdatesEnabled) {
        YTKACEEvaluateSponsorTime(receiver, resolved);
    }
    YTKACEPublishPlaybackTime(receiver, resolved);
}

static void YTKACEMutatedVideoTimeChanged(id receiver,
                                          SEL selector,
                                          id video,
                                          double time) {
    if (OriginalMutatedVideoTimeChanged != NULL) {
        ((void (*)(id, SEL, id, double))OriginalMutatedVideoTimeChanged)(
            receiver, selector, video, time
        );
    }
    double current = YTKACEDoubleMessage(receiver, @[@"currentVideoMediaTime"]);
    double resolved = current > 0.0 ? current : time;
    if (YTKACESponsorTimeUpdatesEnabled) {
        YTKACEEvaluateSponsorTime(receiver, resolved);
    }
    YTKACEPublishPlaybackTime(receiver, resolved);
}

static BOOL YTKACETrackGeometry(UIView *target, CGFloat *thickness,
                                CGFloat *offset) {
    CGFloat width = CGRectGetWidth(target.bounds);
    if (width <= 0.0) return NO;
    CGFloat bestWidth = 0.0;
    CGFloat bestHeight = 0.0;
    CGFloat bestY = 0.0;
    BOOL found = NO;
    NSMutableArray<UIView *> *pending = [NSMutableArray arrayWithObject:target];
    NSUInteger visited = 0;
    while (pending.count != 0 && visited < 60) {
        UIView *node = pending.firstObject;
        [pending removeObjectAtIndex:0];
        visited++;
        if (node != target && !node.hidden && node.alpha > 0.05) {
            CGRect frame = [node convertRect:node.bounds toView:target];
            CGFloat nodeWidth = CGRectGetWidth(frame);
            CGFloat nodeHeight = CGRectGetHeight(frame);
            if (nodeWidth >= width * 0.55 && nodeHeight > 0.5 && nodeHeight <= 16.0) {
                BOOL better = !found;
                if (!better && nodeWidth > bestWidth + 2.0) better = YES;
                else if (!better && nodeWidth >= bestWidth - 2.0) {
                    if (CGRectGetMinY(frame) > bestY + 0.5) better = YES;
                    else if (fabs(CGRectGetMinY(frame) - bestY) <= 0.5 &&
                             nodeHeight > bestHeight) better = YES;
                }
                if (better) {
                    bestWidth = nodeWidth;
                    bestHeight = nodeHeight;
                    bestY = CGRectGetMinY(frame);
                    found = YES;
                }
            }
        }
        [pending addObjectsFromArray:node.subviews];
    }
    if (!found) return NO;
    *thickness = bestHeight;
    *offset = bestY;
    return YES;
}

static void YTKACERenderSponsorMarkers(UIView *receiver, UIView *target,
                                       BOOL fullHeight) {
    CAShapeLayer *container =
        objc_getAssociatedObject(receiver, YTKACESponsorMarkerAssociation);
    if (container == nil) {
        container = [CAShapeLayer layer];
        container.name = @"YTKACESponsorMarkers";
        objc_setAssociatedObject(receiver,
                                 YTKACESponsorMarkerAssociation,
                                 container,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    BOOL reattached = NO;
    if (container.superlayer != target.layer) {
        [container removeFromSuperlayer];
        [target.layer addSublayer:container];
        reattached = YES;
    }
    container.frame = target.bounds;
    container.zPosition = 10000.0;

    id controller = YTKACECurrentSponsorController;
    NSArray<NSDictionary<NSString *, id> *> *segments =
        objc_getAssociatedObject(controller, YTKACESponsorSegmentsAssociation);
    double duration = YTKACEDoubleMessage(
        controller,
        @[@"currentVideoTotalMediaTime", @"currentVideoTotalTime",
          @"currentVideoDuration", @"totalMediaTime"]
    );
    BOOL enabled = YTKACESponsorBlockEnabled() && duration > 0.0 && segments.count != 0;
    container.hidden = !enabled;
    if (!enabled) return;

    CGFloat width = CGRectGetWidth(target.bounds);
    CGFloat height = CGRectGetHeight(target.bounds);
    NSArray *renderedSegments = objc_getAssociatedObject(
        receiver, YTKACESponsorRenderedSegmentsAssociation);
    BOOL rebuild = renderedSegments != segments || container.sublayers.count != segments.count;
    if (rebuild) {
        [container.sublayers makeObjectsPerformSelector:@selector(removeFromSuperlayer)];
        for (NSDictionary<NSString *, id> *segment in segments) {
            CALayer *marker = [CALayer layer];
            NSString *category = [segment[@"category"] isKindOfClass:NSString.class]
                ? segment[@"category"] : @"sponsor";
            marker.backgroundColor = YTKACESponsorCategoryColor(category).CGColor;
            marker.zPosition = 1.0;
            [container addSublayer:marker];
        }
        objc_setAssociatedObject(receiver,
                                 YTKACESponsorRenderedSegmentsAssociation,
                                 segments,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    CGFloat trackThickness = 2.0;
    CGFloat trackOffset = MAX(0.0, height - 2.0);
    if (!fullHeight) {
        CGFloat measured = 0.0;
        CGFloat measuredOffset = 0.0;
        if (YTKACETrackGeometry(target, &measured, &measuredOffset)) {
            trackThickness = measured;
            trackOffset = measuredOffset;
        }
    }
    CGRect previousBounds = [objc_getAssociatedObject(
        receiver, YTKACESponsorMarkerBoundsAssociation) CGRectValue];
    double previousDuration = [objc_getAssociatedObject(
        receiver, YTKACESponsorMarkerDurationAssociation) doubleValue];
    CGRect signature = CGRectMake(CGRectGetWidth(target.bounds),
                                  CGRectGetHeight(target.bounds),
                                  trackThickness, trackOffset);
    if (!rebuild && !reattached && CGRectEqualToRect(previousBounds, signature) &&
        fabs(previousDuration - duration) < 0.001) return;
    objc_setAssociatedObject(receiver,
                             YTKACESponsorMarkerBoundsAssociation,
                             [NSValue valueWithCGRect:signature],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(receiver,
                             YTKACESponsorMarkerDurationAssociation,
                             @(duration),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [segments enumerateObjectsUsingBlock:
        ^(NSDictionary<NSString *, id> *segment, NSUInteger index, __unused BOOL *stop) {
        double start = [segment[@"start"] doubleValue];
        double end = MIN([segment[@"end"] doubleValue], duration);
        CALayer *marker = container.sublayers[index];
        marker.hidden = end <= start;
        if (marker.hidden) return;
        CGFloat markerHeight = fullHeight ? MAX(height, 1.0) : trackThickness;
        marker.frame = CGRectMake((CGFloat)(start / duration) * width,
                                  fullHeight ? 0.0 : trackOffset,
                                  MAX(1.0, (CGFloat)((end - start) / duration) * width),
                                  markerHeight);
    }];
    [CATransaction commit];
}

static void YTKACEPlayerBarLayout(UIView *receiver, SEL selector) {
    if (OriginalPlayerBarLayout != NULL) {
        ((void (*)(id, SEL))OriginalPlayerBarLayout)(receiver, selector);
    }

    YTKACEConfigureTapToSeek(receiver);

    [YTKACESponsorBars addObject:receiver];
    UIView *target = receiver;
    for (UIView *subview in receiver.subviews) {
        if ([NSStringFromClass(subview.class) isEqualToString:@"YTModularPlayerBarView"]) {
            target = subview;
            break;
        }
    }
    YTKACERenderSponsorMarkers(receiver, target, NO);
}

static void YTKACEMiniplayerBarLayout(UIView *receiver, SEL selector) {
    if (OriginalMiniplayerBarLayout != NULL) {
        ((void (*)(id, SEL))OriginalMiniplayerBarLayout)(receiver, selector);
    }
    [YTKACESponsorBars addObject:receiver];
    YTKACEApplyProgressStyleToBar(receiver);
    YTKACERenderSponsorMarkers(receiver, receiver, YES);
}

void YTKACEInstallSponsorBlockHooks(void) {
    if (YTKACESponsorBars == nil) {
        YTKACESponsorBars = [NSHashTable weakObjectsHashTable];
    }
    YTKACERefreshPlaybackTimePreferenceState();
    if (YTKACEPlaybackPreferenceObserver == nil) {
        YTKACEPlaybackPreferenceObserver = [NSNotificationCenter.defaultCenter
            addObserverForName:YTKACEPreferencesDidChangeNotification
            object:nil
            queue:NSOperationQueue.mainQueue
            usingBlock:^(__unused NSNotification *notification) {
                YTKACERefreshPlaybackTimePreferenceState();
            }];
    }
    YTKACEInstallInstanceHook(@"YTPlayerViewController",
                              @"playbackController:didActivateVideo:withPlaybackData:",
                              (IMP)YTKACEDidActivateVideo,
                              &OriginalDidActivateVideo);
    YTKACEInstallInstanceHook(@"YTPlayerViewController",
                              @"singleVideo:currentVideoTimeDidChange:",
                              (IMP)YTKACESingleVideoTimeChanged,
                              &OriginalSingleVideoTimeChanged);
    YTKACEInstallInstanceHook(@"YTPlayerViewController",
                              @"potentiallyMutatedSingleVideo:currentVideoTimeDidChange:",
                              (IMP)YTKACEMutatedVideoTimeChanged,
                              &OriginalMutatedVideoTimeChanged);
    YTKACEInstallInstanceHook(@"YTMainAppVideoPlayerOverlayViewController",
                              @"doubleTapToSeekController:didSeekToTime:toleranceBefore:toleranceAfter:seekSource:",
                              (IMP)YTKACEDoubleTapDidSeek,
                              &OriginalDoubleTapDidSeek);
    YTKACEInstallInstanceHook(@"YTInlinePlayerBarContainerView",
                              @"layoutSubviews",
                              (IMP)YTKACEPlayerBarLayout,
                              &OriginalPlayerBarLayout);
    YTKACEInstallInstanceHook(@"YTWatchFloatingMiniplayerProgressBarView",
                              @"layoutSubviews",
                              (IMP)YTKACEMiniplayerBarLayout,
                              &OriginalMiniplayerBarLayout);
}

// Seconds the auto-skipped segments take out of the current video.
double YTKACESponsorSkippedSeconds(void) {
    double total = 0.0;
    for (NSDictionary *segment in YTKACESponsorActiveSegments()) {
        NSString *category = [segment[@"category"] isKindOfClass:NSString.class] ? segment[@"category"] : @"sponsor";
        if (YTKACESponsorCategoryBehavior(category) != 0) continue;
        if (![segment[@"action"] ?: @"skip" isEqualToString:@"skip"]) continue;
        total += MAX(0.0, [segment[@"end"] doubleValue] - [segment[@"start"] doubleValue]);
    }
    return total;
}

// Feed previews: segment marks on their progress bar too.
void YTKACESponsorMarkInlineScrubber(UIView *bar) {
    if (bar == nil || YTKACESponsorBars == nil) return;
    [YTKACESponsorBars addObject:bar];
    YTKACERenderSponsorMarkers(bar, bar, NO);
}
