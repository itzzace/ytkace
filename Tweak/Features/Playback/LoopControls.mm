#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../../UI/Assets.h"
#import "../../UI/OverlayButtonHost.h"
#import "../../Runtime/Localization.h"
#import "../Downloads/DownloadLog.h"

#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>

static IMP OriginalSetLoopMode;
static IMP OriginalAutonavInit;
// Set while YTKACE itself sets the loop mode, so only YouTube's own switch counts as the user.
static BOOL YTKACESettingLoopMode;
// YouTube resets the loop mode by itself after a video opens, when its "watch
// next" data arrives (seen on 21.51.1). Holds when the video opened while that
// is still to come, else 0.
static CFTimeInterval YTKACELoopResetExpectedSince;
static void YTKACEApplyLoop(id player, BOOL enabled);

static BOOL YTKACELoopActive(void) {
    return YTKACEFeatureEnabled(YTKACELoopKey) &&
        [NSUserDefaults.standardUserDefaults boolForKey:@"defaultLoop_enabled"];
}

@interface YTKACELoopCoordinator : NSObject
+ (instancetype)sharedCoordinator;
@property(nonatomic, weak) UIView *overlay;
@property(nonatomic, weak) UIButton *button;
@property(nonatomic, weak) AVPlayer *player;
- (void)toggleLoop;
- (void)updateButton;
@end

@implementation YTKACELoopCoordinator

+ (instancetype)sharedCoordinator {
    static YTKACELoopCoordinator *coordinator;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        coordinator = [YTKACELoopCoordinator new];
        [NSNotificationCenter.defaultCenter
            addObserver:coordinator
               selector:@selector(playerFinished:)
                   name:AVPlayerItemDidPlayToEndTimeNotification
                 object:nil];
    });
    return coordinator;
}

// Every loop button made (one per player overlay; the ⋯ menu's row reads whichever it finds).
static NSHashTable<UIButton *> *YTKACELoopButtons(void) {
    static NSHashTable *buttons;
    if (buttons == nil) buttons = [NSHashTable weakObjectsHashTable];
    return buttons;
}

- (void)updateButton {
    if (self.button != nil) [YTKACELoopButtons() addObject:self.button];
    for (UIButton *button in YTKACELoopButtons()) {
        button.tintColor = YTKACELoopActive() ? UIColor.systemRedColor : UIColor.whiteColor;
        // The ⋯ menu row reads this to show whether loop is on.
        button.accessibilityValue = YTKACELoopActive() ? YTKACELocalized(@"On") : nil;
    }
}

- (AVPlayer *)playerInLayer:(CALayer *)layer {
    if ([layer isKindOfClass:AVPlayerLayer.class]) {
        AVPlayer *player = ((AVPlayerLayer *)layer).player;
        if (player != nil) {
            return player;
        }
    }
    for (CALayer *child in layer.sublayers) {
        AVPlayer *player = [self playerInLayer:child];
        if (player != nil) {
            return player;
        }
    }
    return nil;
}

- (AVPlayer *)activePlayer {
    UIView *root = self.overlay;
    while (root.superview != nil) {
        root = root.superview;
    }
    return [self playerInLayer:root.layer];
}

- (id)autonavController {
    SEL eventsSelector = NSSelectorFromString(@"eventsDelegate");
    id delegate = [self.overlay respondsToSelector:eventsSelector]
        ? ((id (*)(id, SEL))objc_msgSend)(self.overlay, eventsSelector)
        : nil;
    SEL parentSelector = NSSelectorFromString(@"parentViewController");
    id parent = [delegate respondsToSelector:parentSelector]
        ? ((id (*)(id, SEL))objc_msgSend)(delegate, parentSelector)
        : nil;
    SEL overlaySelector = NSSelectorFromString(@"activeVideoPlayerOverlay");
    id playerOverlay = [parent respondsToSelector:overlaySelector]
        ? ((id (*)(id, SEL))objc_msgSend)(parent, overlaySelector)
        : nil;
    @try {
        return [playerOverlay valueForKey:@"_autonavController"];
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

- (void)playerFinished:(NSNotification *)notification {
    if (!YTKACELoopActive() || notification.object != self.player.currentItem) {
        return;
    }
    [self.player seekToTime:kCMTimeZero
            toleranceBefore:kCMTimeZero
             toleranceAfter:kCMTimeZero
          completionHandler:^(__unused BOOL finished) {
              [self.player play];
          }];
}

- (void)toggleLoop {
    BOOL enabled = ![NSUserDefaults.standardUserDefaults
        boolForKey:@"defaultLoop_enabled"];
    [NSUserDefaults.standardUserDefaults setBool:enabled
                                          forKey:@"defaultLoop_enabled"];
    id controller = [self autonavController];
    SEL loopSelector = NSSelectorFromString(@"setLoopMode:");
    if ([controller respondsToSelector:loopSelector]) {
        YTKACESettingLoopMode = YES;
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(
            controller, loopSelector, enabled ? 2 : 0
        );
        YTKACESettingLoopMode = NO;
    }
    UIResponder *responder = self.overlay;
    while (responder != nil && ![NSStringFromClass(responder.class) isEqualToString:@"YTPlayerViewController"]) {
        responder = responder.nextResponder;
    }
    YTKACEApplyLoop(responder, enabled);
    self.player = [self activePlayer];
    self.player.actionAtItemEnd = enabled
        ? AVPlayerActionAtItemEndNone
        : AVPlayerActionAtItemEndPause;
    [self updateButton];
}

@end

static id YTKACELoopGet(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (object == nil || ![object respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

// Loop one on a player: the overlay's loop mode (YouTube's own repeat) and the
// video's own looping flag underneath, in case the mode doesn't reach it.
static void YTKACEApplyLoop(id player, BOOL enabled) {
    if (player == nil) return;
    id overlay = YTKACELoopGet(player, @"activeVideoPlayerOverlay");
    SEL loopSelector = NSSelectorFromString(@"setLoopMode:");
    if ([overlay respondsToSelector:loopSelector]) {
        YTKACESettingLoopMode = YES;
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(overlay, loopSelector, enabled ? 2 : 0);
        YTKACESettingLoopMode = NO;
    }
    id delegate = YTKACELoopGet(YTKACELoopGet(player, @"activeVideo"), @"delegate");
    SEL loopingSelector = NSSelectorFromString(@"setLoopingEnabled:");
    if ([delegate respondsToSelector:loopingSelector]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(delegate, loopingSelector, enabled);
    }
}

// Each new video: YouTube can reset repeat without going through setLoopMode:,
// so it's put back here.
void YTKACELoopVideoActivated(id player) {
    YTKACELoopResetExpectedSince = CACurrentMediaTime();
    if (!YTKACELoopActive()) return;
    YTKACEApplyLoop(player, YES);
    YTKACEDebugLog(@"loop", @"applied on new video");
}

// Whether a loop-off call is the user's own Loop switch: not the reset for a
// new video (which can take long on a slow network), and right after a tap.
// VoiceOver and Switch Control act without touch events.
static BOOL YTKACELoopOffFromUser(void) {
    const CFTimeInterval since = YTKACELoopResetExpectedSince;
    YTKACELoopResetExpectedSince = 0;
    if (since > 0 && CACurrentMediaTime() - since < 20.0) return NO;
    return YTKACESecondsSinceTouch() < 1.0 || UIAccessibilityIsVoiceOverRunning() ||
        UIAccessibilityIsSwitchControlRunning();
}

static void YTKACESetLoopMode(id receiver, SEL selector, NSInteger mode) {
    // YouTube's own Loop switch turned off: our loop turns off with it, instead of forcing it
    // back on (and on every video after).
    if (!YTKACESettingLoopMode && mode == 0 && YTKACELoopOffFromUser() && YTKACELoopActive()) {
        [NSUserDefaults.standardUserDefaults setBool:NO forKey:@"defaultLoop_enabled"];
        [YTKACELoopCoordinator.sharedCoordinator updateButton];
        YTKACEDebugLog(@"loop", @"turned off from YouTube's switch");
    }
    NSInteger effective = YTKACELoopActive() && !YTKACESettingLoopMode ? 2 : mode;
    if (OriginalSetLoopMode != NULL) {
        ((void (*)(id, SEL, NSInteger))OriginalSetLoopMode)(
            receiver, selector, effective
        );
    }
}

static id YTKACEAutonavInit(id receiver, SEL selector, id parentResponder) {
    // YouTube sets up the controller's loop mode itself here; that isn't the user's switch.
    YTKACELoopResetExpectedSince = CACurrentMediaTime();
    YTKACESettingLoopMode = YES;
    id result = OriginalAutonavInit == NULL
        ? receiver
        : ((id (*)(id, SEL, id))OriginalAutonavInit)(
            receiver, selector, parentResponder
        );
    YTKACESettingLoopMode = NO;
    if (YTKACELoopActive()) {
        SEL loopSelector = NSSelectorFromString(@"setLoopMode:");
        if ([result respondsToSelector:loopSelector]) {
            YTKACESettingLoopMode = YES;
            ((void (*)(id, SEL, NSInteger))objc_msgSend)(
                result, loopSelector, 2
            );
            YTKACESettingLoopMode = NO;
        }
    }
    return result;
}

void YTKACEInstallLoopHooks(void) {
    YTKACEInstallInstanceHook(@"YTAutoplayAutonavController",
                              @"setLoopMode:",
                              (IMP)YTKACESetLoopMode,
                              &OriginalSetLoopMode);
    YTKACEInstallInstanceHook(@"YTAutoplayAutonavController",
                              @"initWithParentResponder:",
                              (IMP)YTKACEAutonavInit,
                              &OriginalAutonavInit);

    YTKACERegisterOverlayConfigurator(@"loop", ^(UIView *overlay, UIStackView *stack) {
        YTKACELoopCoordinator *coordinator = YTKACELoopCoordinator.sharedCoordinator;
        coordinator.overlay = overlay;
        UIButton *button = YTKACEOverlayButton(
            stack,
            @"YTKACE Loop",
            @"repeat",
            coordinator,
            @selector(toggleLoop)
        );
        UIImageSymbolConfiguration *configuration =
            [UIImageSymbolConfiguration configurationWithPointSize:21.0
                                                            weight:UIImageSymbolWeightMedium];
        [button setImage:[[YTKACEAssetImage(@"repeat_24pt_3x_Normal", @"repeat")
            imageByApplyingSymbolConfiguration:configuration]
            imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]
                  forState:UIControlStateNormal];
        coordinator.button = button;
        button.hidden = !YTKACEFeatureEnabled(YTKACELoopKey);
        [coordinator updateButton];
    });
}
