#import <UIKit/UIKit.h>
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"
#import "../../UI/OverlayButtonHost.h"
#import "../../UI/Notice.h"
#import "../../Runtime/Localization.h"

#import <objc/message.h>
#import <objc/runtime.h>

// Smaller player, Shorts and comments options that each come down to one or
// two YouTube methods.

static BOOL YTKACEOn(NSString *key) {
    return YTKACEFeatureEnabled([@"YTKACE.Preference." stringByAppendingString:key]);
}

static id YTKACEGet(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return object != nil && [object respondsToSelector:selector]
        ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

#pragma mark - Fullscreen title

static IMP OriginalTitleViewHidden;

static BOOL YTKACETitleViewHidden(id receiver, SEL selector) {
    if (YTKACEOn(@"Player.FullscreenTitleHidden")) return YES;
    return ((BOOL (*)(id, SEL))OriginalTitleViewHidden)(receiver, selector);
}

#pragma mark - Time left

// 0: YouTube decides (tap to switch), 1: always time left, 2: never.
static NSInteger YTKACETimeLeftMode(void) {
    return [YTKACEPreferenceObject(@"YTKACE.Preference.Overlay.TimeLeft") integerValue];
}

static IMP OriginalSetShowsTimeLeft;

static void YTKACESetShowsTimeLeft(id receiver, SEL selector, BOOL show) {
    NSInteger mode = YTKACETimeLeftMode();
    if (mode == 1) show = YES;
    if (mode == 2) show = NO;
    ((void (*)(id, SEL, BOOL))OriginalSetShowsTimeLeft)(receiver, selector, show);
}

static IMP OriginalSetActiveSingleVideo;

static void YTKACESetActiveSingleVideo(id receiver, SEL selector, id video) {
    ((void (*)(id, SEL, id))OriginalSetActiveSingleVideo)(receiver, selector, video);
    if (YTKACETimeLeftMode() != 1) return;
    id bar = YTKACEGet(receiver, @"playerBar");
    SEL setter = NSSelectorFromString(@"setShouldDisplayTimeRemaining:");
    if ([bar respondsToSelector:setter]) ((void (*)(id, SEL, BOOL))objc_msgSend)(bar, setter, YES);
}

#pragma mark - Chapter snapping

static IMP OriginalScrubToChapter;

static void YTKACEScrubToChapter(id receiver, SEL selector, id bar, CGFloat time, BOOL snap) {
    if (YTKACEOn(@"Player.ChapterSnapDisabled")) snap = NO;
    ((void (*)(id, SEL, id, CGFloat, BOOL))OriginalScrubToChapter)(receiver, selector, bar, time, snap);
}

#pragma mark - Original audio

// Auto-dubbed videos start in your language. With this on the video's own
// language plays instead, once per video, so picking a track by hand sticks.
static const void *YTKACEAudioPickedKey = &YTKACEAudioPickedKey;

static void YTKACEPickOriginalAudio(id controller) {
    if (!YTKACEOn(@"Playback.OriginalAudio")) return;
    if (objc_getAssociatedObject(controller, YTKACEAudioPickedKey) != nil) return;
    id tracks = nil;
    @try {
        tracks = [controller valueForKey:@"_availableAudioTracks"];
    } @catch (__unused NSException *exception) {
        return;
    }
    if (![tracks isKindOfClass:NSArray.class] || [tracks count] < 2) return;
    objc_setAssociatedObject(controller, YTKACEAudioPickedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    id original = nil;
    BOOL defaultIsOriginal = NO;
    for (id track in tracks) {
        NSString *identifier = YTKACEGet(track, @"id_p");
        // YouTube marks the video's own audio with a ".4" id.
        BOOL isOriginal = [identifier isKindOfClass:NSString.class] && [identifier hasSuffix:@".4"];
        if (isOriginal) original = track;
        SEL isDefault = NSSelectorFromString(@"audioIsDefault");
        if (isOriginal && [track respondsToSelector:isDefault] &&
            ((BOOL (*)(id, SEL))objc_msgSend)(track, isDefault)) {
            defaultIsOriginal = YES;
        }
    }
    if (original == nil || defaultIsOriginal) return;
    SEL switcher = NSSelectorFromString(@"switchToAudioTrack:source:");
    if (![controller respondsToSelector:switcher]) return;
    ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(controller, switcher, original, 0);
    YTKACEDebugLog(@"audio", @"switched to original track %@", YTKACEGet(original, @"id_p"));
}

static IMP OriginalAudioSetActiveVideo;
static IMP OriginalAudioFormatsChanged;
static IMP OriginalLegacyAudioSetActiveVideo;
static IMP OriginalLegacyAudioFormatsChanged;

static void YTKACEAudioSetActiveVideo(id receiver, SEL selector, id video) {
    objc_setAssociatedObject(receiver, YTKACEAudioPickedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ((void (*)(id, SEL, id))OriginalAudioSetActiveVideo)(receiver, selector, video);
}

static void YTKACEAudioFormatsChanged(id receiver, SEL selector, id video, id formats) {
    ((void (*)(id, SEL, id, id))OriginalAudioFormatsChanged)(receiver, selector, video, formats);
    YTKACEPickOriginalAudio(receiver);
}

static void YTKACELegacyAudioSetActiveVideo(id receiver, SEL selector, id video) {
    objc_setAssociatedObject(receiver, YTKACEAudioPickedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ((void (*)(id, SEL, id))OriginalLegacyAudioSetActiveVideo)(receiver, selector, video);
}

static void YTKACELegacyAudioFormatsChanged(id receiver, SEL selector, id video, id formats) {
    ((void (*)(id, SEL, id, id))OriginalLegacyAudioFormatsChanged)(receiver, selector, video, formats);
    YTKACEPickOriginalAudio(receiver);
}

#pragma mark - Shorts

static IMP OriginalReelTopBarMove;
static IMP OriginalReelTopBarSetHidden;

// What YouTube last asked for, so turning Remove Top Bar off can show the bar again right away.
static const void *YTKACEReelTopBarWantsHiddenKey = &YTKACEReelTopBarWantsHiddenKey;
static NSHashTable<UIView *> *YTKACEReelTopBars;

static void YTKACEApplyReelTopBar(UIView *bar) {
    BOOL wanted = [objc_getAssociatedObject(bar, YTKACEReelTopBarWantsHiddenKey) boolValue];
    ((void (*)(id, SEL, BOOL))OriginalReelTopBarSetHidden)(bar, @selector(setHidden:),
                                                           wanted || YTKACEOn(@"Shorts.TopBarHidden"));
}

static void YTKACEReelTopBarMove(UIView *receiver, SEL selector) {
    ((void (*)(id, SEL))OriginalReelTopBarMove)(receiver, selector);
    if (receiver.window == nil) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        YTKACEReelTopBars = [NSHashTable weakObjectsHashTable];
        [NSNotificationCenter.defaultCenter addObserverForName:YTKACEPreferencesDidChangeNotification object:nil
                                                         queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            if (![note.userInfo[@"key"] isEqual:@"YTKACE.Preference.Shorts.TopBarHidden"]) return;
            for (UIView *bar in YTKACEReelTopBars.allObjects) YTKACEApplyReelTopBar(bar);
        }];
    });
    [YTKACEReelTopBars addObject:receiver];
    YTKACEApplyReelTopBar(receiver);
}

static void YTKACEReelTopBarSetHidden(id receiver, SEL selector, BOOL hidden) {
    objc_setAssociatedObject(receiver, YTKACEReelTopBarWantsHiddenKey, @(hidden), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ((void (*)(id, SEL, BOOL))OriginalReelTopBarSetHidden)(receiver, selector,
                                                           hidden || YTKACEOn(@"Shorts.TopBarHidden"));
}

// "Add a comment" box some Shorts show along the bottom.
static IMP OriginalSetBottomActionBar;

static void YTKACESetBottomActionBar(id receiver, SEL selector, id view) {
    if (YTKACEOn(@"Shorts.CommentBoxHidden")) return;
    ((void (*)(id, SEL, id))OriginalSetBottomActionBar)(receiver, selector, view);
}

#pragma mark - Comments header

static IMP OriginalPanelHeaderLayout;

static void YTKACEPanelHeaderLayout(UIView *receiver, SEL selector) {
    ((void (*)(id, SEL))OriginalPanelHeaderLayout)(receiver, selector);
    if (YTKACEOn(@"Comments.InfoHidden")) {
        UIView *info = YTKACEGet(receiver, @"informationButton");
        if ([info isKindOfClass:UIView.class]) info.hidden = YES;
    }
    if (YTKACEOn(@"Comments.SortHidden")) {
        UIView *sort = YTKACEGet(receiver, @"sortFilterMenuButton");
        if ([sort isKindOfClass:UIView.class]) sort.hidden = YES;
    }
    if (YTKACEOn(@"Comments.CommunityHidden")) {
        for (UIView *button in receiver.subviews) {
            if (![NSStringFromClass(button.class) isEqualToString:@"YTQTMButton"]) continue;
            id renderer = nil;
            @try {
                renderer = [button valueForKey:@"_buttonRenderer"];
            } @catch (__unused NSException *exception) {
                continue;
            }
            if ([[renderer description] containsString:@"FEcommunity_page"]) button.hidden = YES;
        }
    }
}

#pragma mark - Mute, Share and Copy Link buttons

void YTKACEShareLinkNatively(NSURL *URL, UIView *source);

static UIViewController *YTKACEControllerOf(UIView *view, NSString *className) {
    for (UIResponder *responder = view; responder != nil; responder = responder.nextResponder) {
        if ([NSStringFromClass(responder.class) isEqualToString:className]) return (UIViewController *)responder;
        if ([responder isKindOfClass:UIViewController.class]) {
            for (UIViewController *parent = (UIViewController *)responder; parent != nil; parent = parent.parentViewController) {
                if ([NSStringFromClass(parent.class) isEqualToString:className]) return parent;
            }
        }
    }
    return nil;
}

static id YTKACEPlayerFor(UIView *view) {
    return YTKACEControllerOf(view, @"YTPlayerViewController");
}

static const void *YTKACEMutedKey = &YTKACEMutedKey;

// Muted by our button: kept on the player, as YouTube has no getter for it.
static BOOL YTKACEPlayerMuted(id player) {
    return player != nil && [objc_getAssociatedObject(player, YTKACEMutedKey) boolValue];
}

static void YTKACESetMuteIcon(UIButton *button, BOOL muted) {
    UIImage *image = [UIImage systemImageNamed:muted ? @"speaker.slash.fill" : @"speaker.wave.2.fill"];
    [button setImage:image forState:UIControlStateNormal];
}

@interface YTKACEPlayerExtraTarget : NSObject
+ (instancetype)shared;
@end

@implementation YTKACEPlayerExtraTarget

+ (instancetype)shared {
    static YTKACEPlayerExtraTarget *target;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ target = [YTKACEPlayerExtraTarget new]; });
    return target;
}

- (void)mute:(UIButton *)button {
    id player = YTKACEPlayerFor(button);
    SEL setter = NSSelectorFromString(@"setMuted:");
    if (![player respondsToSelector:setter]) return;
    BOOL muted = !YTKACEPlayerMuted(player);
    ((void (*)(id, SEL, BOOL))objc_msgSend)(player, setter, muted);
    id video = YTKACEGet(player, @"activeVideo");
    if ([video respondsToSelector:setter]) ((void (*)(id, SEL, BOOL))objc_msgSend)(video, setter, muted);
    objc_setAssociatedObject(player, YTKACEMutedKey, @(muted), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    YTKACESetMuteIcon(button, muted);
    SEL getter = NSSelectorFromString(@"isMuted");
    YTKACEDebugLog(@"mute", @"set %d video=%@ reads=%d", muted, NSStringFromClass([video class]),
                   [video respondsToSelector:getter] ? ((BOOL (*)(id, SEL))objc_msgSend)(video, getter) : -1);
}

- (void)share:(UIButton *)button {
    // The iOS share sheet: the player's own share only offers Copy Link.
    NSString *videoID = YTKACEGet(YTKACEPlayerFor(button), @"currentVideoID");
    YTKACEDebugLog(@"share", @"button video=%@", videoID);
    if (![videoID isKindOfClass:NSString.class] || videoID.length == 0) return;
    YTKACEShareLinkNatively([NSURL URLWithString:[@"https://youtu.be/" stringByAppendingString:videoID]], button);
}

- (void)copyLink:(UIButton *)button {
    id player = YTKACEPlayerFor(button);
    NSString *videoID = YTKACEGet(player, @"currentVideoID");
    if (![videoID isKindOfClass:NSString.class] || videoID.length == 0) return;
    double time = 0.0;
    SEL timeSelector = NSSelectorFromString(@"currentVideoMediaTime");
    if ([player respondsToSelector:timeSelector]) time = ((double (*)(id, SEL))objc_msgSend)(player, timeSelector);
    NSString *link = time >= 1.0
        ? [NSString stringWithFormat:@"https://youtu.be/%@?t=%ld", videoID, (long)time]
        : [NSString stringWithFormat:@"https://youtu.be/%@", videoID];
    UIPasteboard.generalPasteboard.string = link;
    YTKACEShowNotice(YTKACELocalized(@"Link copied"));
}

@end

static void YTKACERegisterExtraButtons(void) {
    YTKACERegisterOverlayConfigurator(@"mute", ^(UIView *overlay, UIStackView *stack) {
        UIButton *button = YTKACEOverlayButton(stack, @"YTKACE Mute", @"speaker.wave.2.fill",
                                               YTKACEPlayerExtraTarget.shared, @selector(mute:));
        button.hidden = !YTKACEOn(@"Player.MuteButton");
        if (!button.hidden) YTKACESetMuteIcon(button, YTKACEPlayerMuted(YTKACEPlayerFor(overlay)));
    });
    YTKACERegisterOverlayConfigurator(@"share", ^(__unused UIView *overlay, UIStackView *stack) {
        UIButton *button = YTKACEOverlayButton(stack, @"YTKACE Share", @"square.and.arrow.up",
                                               YTKACEPlayerExtraTarget.shared, @selector(share:));
        button.hidden = !YTKACEOn(@"Player.ShareButton");
    });
    YTKACERegisterOverlayConfigurator(@"copylink", ^(__unused UIView *overlay, UIStackView *stack) {
        UIButton *button = YTKACEOverlayButton(stack, @"YTKACE Copy Link", @"link",
                                               YTKACEPlayerExtraTarget.shared, @selector(copyLink:));
        button.hidden = !YTKACEOn(@"Player.CopyLinkButton");
    });
}

#pragma mark - Hints and top bar

// Disable Hints: YouTube's own "hints disabled" setting, kept on.
static IMP YTKACEHintOriginals[6];

#define YTKACE_HINT_GETTER(index) \
    static BOOL YTKACEHintsDisabled##index(id receiver, SEL selector) { \
        if (YTKACEOn(@"General.HintsDisabled")) return YES; \
        return ((BOOL (*)(id, SEL))YTKACEHintOriginals[index])(receiver, selector); \
    }
#define YTKACE_HINT_SETTER(index) \
    static void YTKACESetHintsDisabled##index(id receiver, SEL selector, BOOL value) { \
        ((void (*)(id, SEL, BOOL))YTKACEHintOriginals[index])(receiver, selector, \
            value || YTKACEOn(@"General.HintsDisabled")); \
    }
YTKACE_HINT_GETTER(0)
YTKACE_HINT_GETTER(1)
YTKACE_HINT_GETTER(2)
YTKACE_HINT_SETTER(3)
YTKACE_HINT_SETTER(4)
YTKACE_HINT_SETTER(5)

#pragma mark - Install

void YTKACEInstallPlayerExtrasHooks(void) {
    YTKACERegisterExtraButtons();
    NSArray<NSString *> *settingsClasses = @[@"YTSettings", @"YTSettingsImpl", @"YTUserDefaults"];
    IMP getters[3] = {(IMP)YTKACEHintsDisabled0, (IMP)YTKACEHintsDisabled1, (IMP)YTKACEHintsDisabled2};
    IMP setters[3] = {(IMP)YTKACESetHintsDisabled3, (IMP)YTKACESetHintsDisabled4, (IMP)YTKACESetHintsDisabled5};
    for (NSUInteger index = 0; index < 3; index++) {
        YTKACEInstallInstanceHook(settingsClasses[index], @"areHintsDisabled", getters[index], &YTKACEHintOriginals[index]);
        YTKACEInstallInstanceHook(settingsClasses[index], @"setHintsDisabled:", setters[index], &YTKACEHintOriginals[index + 3]);
    }
    YTKACEInstallInstanceHook(@"YTMainAppControlsOverlayView", @"titleViewHidden",
                              (IMP)YTKACETitleViewHidden, &OriginalTitleViewHidden);
    YTKACEInstallInstanceHook(@"YTInlinePlayerBarContainerView", @"setShouldDisplayTimeRemaining:",
                              (IMP)YTKACESetShowsTimeLeft, &OriginalSetShowsTimeLeft);
    YTKACEInstallInstanceHook(@"YTPlayerBarController", @"setActiveSingleVideo:",
                              (IMP)YTKACESetActiveSingleVideo, &OriginalSetActiveSingleVideo);
    YTKACEInstallInstanceHook(@"YTInlinePlayerBarContainerView",
                              @"inlinePlayerBarView:didScrubToChapteredTime:shouldSnap:",
                              (IMP)YTKACEScrubToChapter, &OriginalScrubToChapter);
    YTKACEInstallInstanceHook(@"YTAudioTrackSwitchControllerImpl", @"setActiveVideo:",
                              (IMP)YTKACEAudioSetActiveVideo, &OriginalAudioSetActiveVideo);
    YTKACEInstallInstanceHook(@"YTAudioTrackSwitchControllerImpl", @"singleVideo:selectableAudioFormatsDidChange:",
                              (IMP)YTKACEAudioFormatsChanged, &OriginalAudioFormatsChanged);
    YTKACEInstallInstanceHook(@"YTAudioTrackSwitchController", @"setActiveVideo:",
                              (IMP)YTKACELegacyAudioSetActiveVideo, &OriginalLegacyAudioSetActiveVideo);
    YTKACEInstallInstanceHook(@"YTAudioTrackSwitchController", @"singleVideo:selectableAudioFormatsDidChange:",
                              (IMP)YTKACELegacyAudioFormatsChanged, &OriginalLegacyAudioFormatsChanged);
    YTKACEInstallInstanceHook(@"YTReelTopBarView", @"didMoveToWindow",
                              (IMP)YTKACEReelTopBarMove, &OriginalReelTopBarMove);
    YTKACEInstallInstanceHook(@"YTReelTopBarView", @"setHidden:",
                              (IMP)YTKACEReelTopBarSetHidden, &OriginalReelTopBarSetHidden);
    YTKACEInstallInstanceHook(@"YTReelWatchRootView", @"setBottomActionBarView:",
                              (IMP)YTKACESetBottomActionBar, &OriginalSetBottomActionBar);
    YTKACEInstallInstanceHook(@"YTEngagementPanelHeaderView", @"layoutSubviews",
                              (IMP)YTKACEPanelHeaderLayout, &OriginalPanelHeaderLayout);
}
