#import "../../YTKACE.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadCoordinator.h"
#import "../Downloads/StreamResolver.h"
#import "../../UI/Assets.h"
#import "../../UI/Notice.h"
#import "../../UI/OverlayButtonHost.h"

#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <math.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import "../Downloads/DownloadLog.h"
#import "../../Runtime/Hooking.h"

// "PiP Only With Button": YouTube may ask for PiP by itself (leaving the app,
// closing a video). Only a tap on the YTKACE PiP button opens a short window
// in which YouTube is allowed to say yes. See YTKACEShortsBlocksPiP.
static CFAbsoluteTime YTKACEPiPUserStartUntil;
BOOL YTKACEPiPUserStartActive(void);

@interface YTKACEPiPCoordinator : NSObject <AVPictureInPictureControllerDelegate>
+ (instancetype)sharedCoordinator;
@property(nonatomic, weak) UIView *overlay;
@property(nonatomic, strong) AVPictureInPictureController *controller;
@property(nonatomic, strong) AVPlayer *player;
@property(nonatomic, strong) AVPlayerItem *playerItem;
@property(nonatomic, strong) AVPlayerLayer *playerLayer;
@property(nonatomic, strong) UIView *playerView;
@property(nonatomic, strong) UIView *loadingView;
@property(nonatomic, strong) id youtubePlayer;
@property(nonatomic, assign) BOOL observingItem;
@property(nonatomic, assign) BOOL polling;
@property(nonatomic, weak) AVPictureInPictureController *nativeController;
@property(nonatomic, assign) double fallbackRate;
- (void)togglePiP;
@end

@implementation YTKACEPiPCoordinator

+ (instancetype)sharedCoordinator {
    static YTKACEPiPCoordinator *coordinator;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        coordinator = [YTKACEPiPCoordinator new];
    });
    return coordinator;
}

- (AVPlayerLayer *)playerLayerInLayer:(CALayer *)layer {
    if ([layer isKindOfClass:AVPlayerLayer.class]) {
        return (AVPlayerLayer *)layer;
    }
    for (CALayer *child in layer.sublayers) {
        AVPlayerLayer *result = [self playerLayerInLayer:child];
        if (result != nil) {
            return result;
        }
    }
    return nil;
}

- (AVPlayerLayer *)activePlayerLayer {
    UIView *root = self.overlay;
    while (root.superview != nil) {
        root = root.superview;
    }
    return [self playerLayerInLayer:root.layer];
}

- (UIWindow *)keyWindow {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] ||
            scene.activationState != UISceneActivationStateForegroundActive) {
            continue;
        }
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow) {
                return window;
            }
        }
    }
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class]) {
            UIWindow *window = ((UIWindowScene *)scene).windows.firstObject;
            if (window != nil) {
                return window;
            }
        }
    }
    return nil;
}

- (BOOL)askResponderForPiP {
    UIResponder *responder = self.overlay;
    NSArray<NSString *> *selectors = @[
        @"startPictureInPicture",
        @"activatePictureInPicture",
        @"startPiP"
    ];
    while (responder != nil) {
        for (NSString *name in selectors) {
            SEL selector = NSSelectorFromString(name);
            if ([responder respondsToSelector:selector]) {
                ((void (*)(id, SEL))objc_msgSend)(responder, selector);
                return YES;
            }
        }
        responder = responder.nextResponder;
    }
    return NO;
}

- (id)currentPlayerResponse {
    id player = [self activeYouTubePlayer];
    for (NSString *name in @[@"contentPlayerResponse", @"playerResponse"]) {
        SEL selector = NSSelectorFromString(name);
        if ([player respondsToSelector:selector]) {
            id response = ((id (*)(id, SEL))objc_msgSend)(player, selector);
            if (response != nil) {
                return response;
            }
        }
    }
    return YTKACEDownloadCoordinator.sharedCoordinator.playerResponse;
}

- (id)activeYouTubePlayer {
    Class overlayClass = NSClassFromString(@"YTMainAppVideoPlayerOverlayViewController");
    UIResponder *responder = self.overlay;
    while (responder != nil) {
        if (overlayClass != Nil && [responder isKindOfClass:overlayClass]) {
            SEL selector = NSSelectorFromString(@"parentViewController");
            if ([responder respondsToSelector:selector]) {
                return ((id (*)(id, SEL))objc_msgSend)(responder, selector);
            }
        }
        responder = responder.nextResponder;
    }
    return nil;
}

- (NSTimeInterval)currentVideoTime {
    id player = self.youtubePlayer ?: [self activeYouTubePlayer];
    for (id target in @[player ?: NSNull.null, self.overlay ?: NSNull.null]) {
        SEL selector = NSSelectorFromString(@"currentVideoMediaTime");
        if (target != NSNull.null && [target respondsToSelector:selector]) {
            double time = ((double (*)(id, SEL))objc_msgSend)(target, selector);
            if (isfinite(time) && time > 0.0) {
                return time;
            }
        }
    }
    return 0.0;
}

- (void)pauseYouTubePlayer {
    self.youtubePlayer = [self activeYouTubePlayer];
    for (NSString *name in @[@"pause", @"suspendPlayback"]) {
        SEL selector = NSSelectorFromString(name);
        if ([self.youtubePlayer respondsToSelector:selector]) {
            ((void (*)(id, SEL))objc_msgSend)(self.youtubePlayer, selector);
        }
    }
}

- (void)resumeYouTubePlayer {
    for (NSString *name in @[@"play", @"resumePlayback"]) {
        SEL selector = NSSelectorFromString(name);
        if ([self.youtubePlayer respondsToSelector:selector]) {
            ((void (*)(id, SEL))objc_msgSend)(self.youtubePlayer, selector);
        }
    }
    self.youtubePlayer = nil;
}

- (UIViewController *)topController {
    UIViewController *controller = [self keyWindow].rootViewController;
    while (controller.presentedViewController != nil) {
        controller = controller.presentedViewController;
    }
    return controller;
}

- (void)showLoading {
    [self hideLoading];
    UIWindow *window = [self keyWindow];
    if (window == nil) {
        return;
    }
    UIView *hud = [[UIView alloc] initWithFrame:CGRectMake(0.0, 0.0, 154.0, 92.0)];
    hud.center = window.center;
    hud.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.92];
    hud.layer.cornerRadius = 14.0;
    UIActivityIndicatorViewStyle style = UIActivityIndicatorViewStyleLarge;
    UIActivityIndicatorView *spinner =
        [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:style];
    spinner.frame = CGRectMake(57.0, 12.0, 40.0, 40.0);
    [spinner startAnimating];
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(8.0, 56.0, 138.0, 24.0)];
    label.text = YTKACELocalized(@"Loading PiP");
    label.textColor = UIColor.whiteColor;
    label.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    label.textAlignment = NSTextAlignmentCenter;
    [hud addSubview:spinner];
    [hud addSubview:label];
    [window addSubview:hud];
    self.loadingView = hud;
}

- (void)hideLoading {
    [self.loadingView removeFromSuperview];
    self.loadingView = nil;
}

- (void)showError:(NSString *)message {
    [self hideLoading];
    Class alertClass = NSClassFromString(@"YTAlertView");
    SEL infoDialog = NSSelectorFromString(@"infoDialog");
    if (alertClass != Nil && [alertClass respondsToSelector:infoDialog]) {
        id alert = ((id (*)(id, SEL))objc_msgSend)(alertClass, infoDialog);
        SEL setTitle = NSSelectorFromString(@"setTitle:");
        SEL setSubtitle = NSSelectorFromString(@"setSubtitle:");
        SEL show = NSSelectorFromString(@"show");
        if ([alert respondsToSelector:setTitle] &&
            [alert respondsToSelector:setSubtitle] &&
            [alert respondsToSelector:show]) {
            ((void (*)(id, SEL, id))objc_msgSend)(alert, setTitle, @"Picture in Picture");
            ((void (*)(id, SEL, id))objc_msgSend)(alert, setSubtitle, message);
            ((void (*)(id, SEL))objc_msgSend)(alert, show);
            return;
        }
    }
    YTKACEShowNotice([NSString stringWithFormat:@"Picture in Picture\n%@", message]);
}

- (void)stopObservingItem {
    if (self.observingItem && self.playerItem != nil) {
        @try {
            [self.playerItem removeObserver:self forKeyPath:@"status"];
        } @catch (__unused NSException *exception) {
        }
    }
    self.observingItem = NO;
}

- (void)clearPlayer {
    self.polling = NO;
    [self stopObservingItem];
    [self.player pause];
    [self.playerView removeFromSuperview];
    self.playerView = nil;
    self.playerLayer = nil;
    self.playerItem = nil;
    self.player = nil;
}

static id YTKACEPiPIvar(id object, const char *name) {
    if (object == nil) return nil;
    Ivar ivar = class_getInstanceVariable(object_getClass(object), name);
    return ivar != NULL ? object_getIvar(object, ivar) : nil;
}

static BOOL YTKACEPiPCall(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (object == nil || ![object respondsToSelector:selector]) return NO;
    ((void (*)(id, SEL))objc_msgSend)(object, selector);
    return YES;
}

static BOOL YTKACEPiPBool(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return object != nil && [object respondsToSelector:selector] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(object, selector);
}

double YTKACECurrentPlaybackRate(void);

// YouTube's own PiP, like YouPiP: instant, and keeps speed, audio track
// and quality because it's the same playback.
- (BOOL)startNativePiP {
    id local = YTKACEPiPIvar([self activeYouTubePlayer], "_playbackController");
    id pipController = YTKACEPiPIvar(local, "_playerPIPController");
    id ml = YTKACEPiPIvar(pipController, "_pipController");
    if (pipController == nil || ml == nil) {
        YTKACEDebugLog(@"pip", @"native unavailable local=%@ pip=%@ ml=%@",
            local != nil ? NSStringFromClass([local class]) : @"nil",
            pipController != nil ? NSStringFromClass([pipController class]) : @"nil",
            ml != nil ? NSStringFromClass([ml class]) : @"nil");
        return NO;
    }
    if (!YTKACEPiPCall(pipController, @"maybeEnablePictureInPicture") &&
        !YTKACEPiPCall(pipController, @"maybeInvokePictureInPicture") &&
        (YTKACEPiPBool(pipController, @"canEnablePictureInPicture") ||
         YTKACEPiPBool(pipController, @"canInvokePictureInPicture"))) {
        if (!YTKACEPiPCall(ml, @"activatePiPController")) YTKACEPiPCall(ml, @"startPictureInPicture");
    }
    AVPictureInPictureController *avpip = YTKACEPiPIvar(ml, "_pictureInPictureController");
    // YouTube only makes its PiP controller when it thinks the account can
    // use PiP (not for free accounts outside the US). Asking makes it.
    if (![avpip isKindOfClass:AVPictureInPictureController.class]) {
        BOOL asked = YTKACEPiPCall(ml, @"activatePiPController");
        avpip = YTKACEPiPIvar(ml, "_pictureInPictureController");
        YTKACEDebugLog(@"pip", @"native controller missing, activate=%d now=%@ canEnable=%d allowed=%d",
            asked, avpip != nil ? NSStringFromClass([avpip class]) : @"nil",
            YTKACEPiPBool(pipController, @"canEnablePictureInPicture"),
            YTKACEPiPBool(pipController, @"isPictureInPictureAllowed"));
    }
    if (![avpip isKindOfClass:AVPictureInPictureController.class]) return NO;
    self.nativeController = avpip;
    [self startNative:avpip attempts:8];
    return YES;
}

- (void)startNative:(AVPictureInPictureController *)avpip attempts:(NSInteger)attempts {
    if (avpip == nil || avpip.isPictureInPictureActive || attempts <= 0) return;
    // A controller YouTube just made can say it's ready and still ignore the
    // first start, so keep asking until it opens.
    if (avpip.isPictureInPicturePossible) [avpip startPictureInPicture];
    __weak YTKACEPiPCoordinator *weakSelf = self;
    __weak AVPictureInPictureController *weakController = avpip;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf startNative:weakController attempts:attempts - 1];
    });
}

- (void)togglePiP {
    if (!YTKACEFeatureEnabled(YTKACEPiPKey)) {
        return;
    }
    YTKACEPiPUserStartUntil = CFAbsoluteTimeGetCurrent() + 4.0;
    if (self.nativeController.isPictureInPictureActive) {
        [self.nativeController stopPictureInPicture];
        return;
    }
    if (self.controller.isPictureInPictureActive) {
        [self.controller stopPictureInPicture];
        return;
    }
    if (![AVPictureInPictureController isPictureInPictureSupported]) {
        [self showError:@"PiP is not supported on this device."];
        return;
    }
    if ([self startNativePiP]) {
        // fall back to our own player if YouTube's PiP didn't start
        __weak YTKACEPiPCoordinator *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            YTKACEPiPCoordinator *strongSelf = weakSelf;
            AVPictureInPictureController *avpip = strongSelf.nativeController;
            BOOL active = avpip.isPictureInPictureActive;
            YTKACEDebugLog(@"pip", @"native active=%d possible=%d", active, avpip.isPictureInPicturePossible);
            if (!active && UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
                [strongSelf startFallbackPiP];
            }
        });
        return;
    }
    [self startFallbackPiP];
}

- (void)startFallbackPiP {
    [self showLoading];
    [self resumeYouTubePlayer];
    [self clearPlayer];
    self.youtubePlayer = [self activeYouTubePlayer];
    NSTimeInterval currentTime = [self currentVideoTime];
    self.fallbackRate = YTKACECurrentPlaybackRate();
    YTKACEStreamOption *option = [YTKACEStreamResolver
        bestPiPVideoFromPlayerResponse:[self currentPlayerResponse]];
    YTKACEDebugLog(@"pip", @"fallback start time=%.1f rate=%.2f stream=%@", currentTime, self.fallbackRate,
        option.qualityLabel ?: (option != nil ? @"?" : @"none"));
    if (option != nil) {
        [self pauseYouTubePlayer];
        self.playerItem = [AVPlayerItem playerItemWithURL:option.URL];
        self.player = [AVPlayer playerWithPlayerItem:self.playerItem];
        self.player.volume = 0.0;
        self.player.allowsExternalPlayback = YES;
        self.player.automaticallyWaitsToMinimizeStalling = YES;
        self.playerView = [[UIView alloc]
            initWithFrame:CGRectMake(-1000.0, -1000.0, 400.0, 300.0)];
        self.playerLayer = [AVPlayerLayer playerLayerWithPlayer:self.player];
        self.playerLayer.frame = self.playerView.bounds;
        self.playerLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        [self.playerView.layer addSublayer:self.playerLayer];
        [[self keyWindow] addSubview:self.playerView];
        AVAudioSession *session = AVAudioSession.sharedInstance;
        [session setCategory:AVAudioSessionCategoryPlayback error:nil];
        [session setActive:YES error:nil];
        self.controller = [[AVPictureInPictureController alloc]
            initWithPlayerLayer:self.playerLayer];
        self.controller.delegate = self;
        self.observingItem = YES;
        [self.playerItem addObserver:self
                         forKeyPath:@"status"
                            options:NSKeyValueObservingOptionInitial |
                                NSKeyValueObservingOptionNew
                            context:NULL];
        if (currentTime > 0.0) {
            CMTime time = CMTimeMakeWithSeconds(currentTime, 1000000000);
            [self.player seekToTime:time
                    toleranceBefore:kCMTimeZero
                     toleranceAfter:kCMTimeZero];
        }
        self.polling = YES;
        [self startPiPWithAttempts:10];
    } else {
        AVPlayerLayer *activeLayer = [self activePlayerLayer];
        if (activeLayer != nil) {
            self.controller = [[AVPictureInPictureController alloc]
                initWithPlayerLayer:activeLayer];
            self.controller.delegate = self;
            self.polling = YES;
            [self startPiPWithAttempts:10];
            return;
        }
        [self showError:@"No playable video stream is available."];
        return;
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    (void)change;
    (void)context;
    if (object != self.playerItem || ![keyPath isEqualToString:@"status"]) {
        return;
    }
    if (self.playerItem.status == AVPlayerItemStatusReadyToPlay) {
        if (!self.polling) {
            self.polling = YES;
            [self startPiPWithAttempts:10];
        }
    } else if (self.playerItem.status == AVPlayerItemStatusFailed) {
        NSString *reason = self.playerItem.error.localizedDescription ?: @"Playback failed.";
        [self showError:reason];
        [self clearPlayer];
        [self resumeYouTubePlayer];
    }
}

- (void)startPiPWithAttempts:(NSInteger)attempts {
    if (self.controller.isPictureInPicturePossible) {
        self.polling = NO;
        [self hideLoading];
        self.player.volume = 1.0;
        const float rate = self.fallbackRate > 0.0 ? (float)self.fallbackRate : 1.0f;
        if (@available(iOS 16.0, *)) self.player.defaultRate = rate;
        [self.player play];
        self.player.rate = rate;
        [self.controller startPictureInPicture];
        return;
    }
    if (attempts <= 0) {
        self.polling = NO;
        [self showError:@"PiP is not available for this video."];
        [self clearPlayer];
        [self resumeYouTubePlayer];
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self startPiPWithAttempts:attempts - 1];
    });
}

- (void)pictureInPictureControllerDidStartPictureInPicture:
    (AVPictureInPictureController *)pictureInPictureController {
    (void)pictureInPictureController;
    [self hideLoading];
}

- (void)pictureInPictureController:
    (AVPictureInPictureController *)pictureInPictureController
    failedToStartPictureInPictureWithError:(NSError *)error {
    (void)pictureInPictureController;
    [self showError:error.localizedDescription ?: @"PiP failed to start."];
    [self clearPlayer];
    [self resumeYouTubePlayer];
}

- (void)pictureInPictureControllerDidStopPictureInPicture:
    (AVPictureInPictureController *)pictureInPictureController {
    (void)pictureInPictureController;
    [self hideLoading];
    // Pick up in the app where PiP got to.
    const double time = self.player != nil ? CMTimeGetSeconds(self.player.currentTime) : NAN;
    SEL seek = NSSelectorFromString(@"seekToTime:");
    if (isfinite(time) && time > 0.0 && [self.youtubePlayer respondsToSelector:seek]) {
        ((void (*)(id, SEL, double))objc_msgSend)(self.youtubePlayer, seek, time);
    }
    YTKACEDebugLog(@"pip", @"fallback stop time=%.1f", time);
    [self clearPlayer];
    [self resumeYouTubePlayer];
}

@end

// With PiP turned on by YTKACE, YouTube doesn't tell its PiP object when the
// video pauses until PiP is open. So iOS is told a paused video is playing
// and starts PiP when you leave the app. Until PiP is open, the paused state
// comes from the player's own state changes; once it's open, YouTube's.
static IMP OriginalPiPMediaState;
static IMP OriginalIsPlaybackPaused;
static const void *YTKACEPiPPausedAssociation = &YTKACEPiPPausedAssociation;
static const NSInteger YTKACEMediaStatePlaying = 3;
static const NSInteger YTKACEMediaStatePaused = 4;

static void YTKACEPiPMediaStateDidChange(id receiver, SEL selector, id video, NSInteger from, NSInteger to) {
    ((void (*)(id, SEL, id, NSInteger, NSInteger))OriginalPiPMediaState)(receiver, selector, video, from, to);
    if (to != YTKACEMediaStatePlaying && to != YTKACEMediaStatePaused) return;
    id ml = YTKACEPiPIvar(receiver, "_pipController");
    if (ml == nil) return;
    objc_setAssociatedObject(ml, YTKACEPiPPausedAssociation, @(to == YTKACEMediaStatePaused), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // iOS asks again only when told to; PiP being open is YouTube's to update.
    AVPictureInPictureController *avpip = YTKACEPiPIvar(ml, "_pictureInPictureController");
    if ([avpip isKindOfClass:AVPictureInPictureController.class] && !avpip.isPictureInPictureActive &&
        [avpip respondsToSelector:@selector(invalidatePlaybackState)]) {
        [avpip invalidatePlaybackState];
    }
}

// The rate of the layer PiP would show, or -1 if there's no way to tell.
static double YTKACEPiPContentRate(AVPictureInPictureController *controller) {
    if (@available(iOS 15.0, *)) {
        AVPictureInPictureControllerContentSource *source = controller.contentSource;
        AVSampleBufferDisplayLayer *layer = source.sampleBufferDisplayLayer;
        if (layer != nil) {
            CMTimebaseRef timebase = NULL;
            if (@available(iOS 14.5, *)) timebase = layer.timebase;
            if (timebase == NULL) timebase = layer.controlTimebase;
            if (timebase != NULL) return CMTimebaseGetRate(timebase);
        }
        AVPlayer *player = source.playerLayer.player;
        if (player != nil) return player.rate;
    }
    AVPlayer *player = controller.playerLayer.player;
    return player != nil ? player.rate : -1.0;
}

static BOOL YTKACEPiPIsPlaybackPaused(id receiver, SEL selector, AVPictureInPictureController *controller) {
    BOOL paused = OriginalIsPlaybackPaused != NULL &&
        ((BOOL (*)(id, SEL, id))OriginalIsPlaybackPaused)(receiver, selector, controller);
    if (![controller isKindOfClass:AVPictureInPictureController.class] || controller.isPictureInPictureActive) return paused;
    const double rate = YTKACEPiPContentRate(controller);
    NSNumber *tracked = objc_getAssociatedObject(receiver, YTKACEPiPPausedAssociation);
    if (rate >= 0.0) return rate == 0.0;
    return tracked != nil ? tracked.boolValue : paused;
}

// With one of YouTube's flags on, when PiP closes, any player YouTube thinks
// can't do PiP (a Short, or one still around from earlier) turns PiP off for
// the shared controller, so leaving the app never starts it again. YTKACE
// decides which videos get PiP, so that shutoff is skipped.
static IMP OriginalPiPDidStop;
static IMP OriginalPiPDeactivate;
static BOOL YTKACEPiPStopping;

BOOL YTKACEPiPUserStartActive(void) {
    if (CFAbsoluteTimeGetCurrent() < YTKACEPiPUserStartUntil) return YES;
    YTKACEPiPCoordinator *coordinator = YTKACEPiPCoordinator.sharedCoordinator;
    return coordinator.nativeController.isPictureInPictureActive ||
        coordinator.controller.isPictureInPictureActive;
}

static void YTKACEPiPDidStop(id receiver, SEL selector) {
    const BOOL previous = YTKACEPiPStopping;
    YTKACEPiPStopping = YES;
    ((void (*)(id, SEL))OriginalPiPDidStop)(receiver, selector);
    YTKACEPiPStopping = previous;
}

static void YTKACEPiPDeactivate(id receiver, SEL selector) {
    if (YTKACEPiPStopping) return;
    ((void (*)(id, SEL))OriginalPiPDeactivate)(receiver, selector);
}

// The server flags YouTube checks before giving a free account PiP.
static IMP OriginalEnablePiP;
static IMP OriginalEnableNonPremiumPiP;

static BOOL YTKACEPiPHotConfigEnabled(id receiver, SEL selector) {
    if (YTKACEFeatureEnabled(YTKACEPiPKey)) return YES;
    IMP original = sel_isEqual(selector, NSSelectorFromString(@"enablePictureInPicture"))
        ? OriginalEnablePiP : OriginalEnableNonPremiumPiP;
    return original != NULL && ((BOOL (*)(id, SEL))original)(receiver, selector);
}

static IMP OriginalPiPFailed;

static void YTKACEPiPFailed(id receiver, SEL selector, AVPictureInPictureController *controller, NSError *error) {
    YTKACEDebugLog(@"pip", @"native failed %@ %ld %@", error.domain, (long)error.code, error.localizedDescription);
    ((void (*)(id, SEL, id, id))OriginalPiPFailed)(receiver, selector, controller, error);
}

void YTKACEInstallPiPHooks(void) {
    YTKACEInstallInstanceHook(@"MLPIPControllerImpl", @"pictureInPictureController:failedToStartPictureInPictureWithError:",
                              (IMP)YTKACEPiPFailed, &OriginalPiPFailed);
    YTKACEInstallInstanceHook(@"YTIIosMediaHotConfig", @"enablePictureInPicture",
                              (IMP)YTKACEPiPHotConfigEnabled, &OriginalEnablePiP);
    YTKACEInstallInstanceHook(@"YTIIosMediaHotConfig", @"enablePipForNonPremiumUsers",
                              (IMP)YTKACEPiPHotConfigEnabled, &OriginalEnableNonPremiumPiP);
    YTKACEInstallInstanceHook(@"YTPlayerPIPController", @"didStopPictureInPicture",
                              (IMP)YTKACEPiPDidStop, &OriginalPiPDidStop);
    YTKACEInstallInstanceHook(@"MLPIPControllerImpl", @"deactivatePiPController",
                              (IMP)YTKACEPiPDeactivate, &OriginalPiPDeactivate);
    YTKACEInstallInstanceHook(@"YTPlayerPIPController", @"singleVideo:mediaStateDidChangeFromState:toState:",
                              (IMP)YTKACEPiPMediaStateDidChange, &OriginalPiPMediaState);
    YTKACEInstallInstanceHook(@"MLPIPControllerImpl", @"pictureInPictureControllerIsPlaybackPaused:",
                              (IMP)YTKACEPiPIsPlaybackPaused, &OriginalIsPlaybackPaused);
    YTKACERegisterOverlayConfigurator(@"pip", ^(UIView *overlay, UIStackView *stack) {
        YTKACEPiPCoordinator.sharedCoordinator.overlay = overlay;
        UIButton *button = YTKACEOverlayButton(
            stack,
            @"YTKACE PiP",
            @"pip",
            YTKACEPiPCoordinator.sharedCoordinator,
            @selector(togglePiP)
        );
        UIImageSymbolConfiguration *configuration =
            [UIImageSymbolConfiguration configurationWithPointSize:21.0
                                                            weight:UIImageSymbolWeightMedium];
        [button setImage:[[YTKACEAssetImage(@"picture_in_picture_24pt_3x_Normal", @"pip")
            imageByApplyingSymbolConfiguration:configuration]
            imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]
                  forState:UIControlStateNormal];
        button.hidden = !YTKACEFeatureEnabled(YTKACEPiPKey);
    });
}
