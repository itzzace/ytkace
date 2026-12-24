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
#import "AudioTrackChoice.h"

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
@property(nonatomic, assign) BOOL nativeStarted;
@property(nonatomic, assign) double fallbackRate;
@property(nonatomic, assign) double fallbackVolume;
@property(nonatomic, copy) NSString *videoID;
@property(nonatomic, strong) id timeObserver;
@property(nonatomic, assign) double startTime;
@property(nonatomic, copy) NSString *captionsURL;
@property(nonatomic, copy) NSArray<NSDictionary *> *captionCues;
@property(nonatomic, copy) NSString *audioTrack;
- (void)togglePiP;
- (id)activeYouTubePlayer;
@end

void YTKACESponsorEvaluatePiP(id seeker, id source, double time); // SponsorHooks.mm
void YTKACESponsorSeekActive(double time);

static id YTKACEPiPGet(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

static NSString *YTKACEPiPVideoID(id object) {
    for (NSString *name in @[@"videoID", @"contentVideoID", @"currentVideoID"]) {
        id value = YTKACEPiPGet(object, name);
        if ([value isKindOfClass:NSString.class] && [value length] != 0) return value;
    }
    return nil;
}

static BOOL YTKACEPiPFloat(id object, NSString *name, float *value) {
    SEL get = NSSelectorFromString(name);
    SEL has = NSSelectorFromString([@"has" stringByAppendingString:
        [[name substringToIndex:1].uppercaseString stringByAppendingString:[name substringFromIndex:1]]]);
    if (object == nil || ![object respondsToSelector:get]) return NO;
    if ([object respondsToSelector:has] && !((BOOL (*)(id, SEL))objc_msgSend)(object, has)) return NO;
    *value = ((float (*)(id, SEL))objc_msgSend)(object, get);
    return isfinite(*value);
}

// YouTube turns loud videos down (loudnessDb in the player response). YTKACE's own player
// does the same, so the sound doesn't jump when PiP takes over.
static double YTKACEPiPNormalizedVolume(id response) {
    id config = YTKACEPiPGet(response, @"playerConfig") ?: YTKACEPiPGet(YTKACEPiPGet(response, @"playerData"), @"playerConfig");
    id audio = YTKACEPiPGet(config, @"audioConfig");
    float db = 0.0f, lkfs = 0.0f, target = -14.0f;
    double gain = 0.0; // dB
    if (YTKACEPiPFloat(audio, @"loudnessDb", &db)) {
        gain = -db;
    } else if (YTKACEPiPFloat(audio, @"trackAbsoluteLoudnessLkfs", &lkfs)) {
        YTKACEPiPFloat(audio, @"loudnessTargetLkfs", &target);
        gain = target - lkfs;
    } else if (YTKACEPiPFloat(audio, @"perceptualLoudnessDb", &db)) {
        gain = -db;
    } else {
        YTKACEDebugLog(@"pip", @"loudness unknown audio=%@", audio != nil ? NSStringFromClass([audio class]) : @"nil");
        return 1.0;
    }
    // Like YouTube: loud videos go down, quiet ones stay as they are.
    const double volume = gain < 0.0 ? MAX(0.05, pow(10.0, gain / 20.0)) : 1.0;
    YTKACEDebugLog(@"pip", @"loudness db=%.2f lkfs=%.2f target=%.2f volume %.2f", db, lkfs, target, volume);
    return volume;
}

// The track YouTube's player plays, like "en.4": the language, then what kind of track it is.
static NSString *YTKACEPiPAudioTrack(id player) {
    id format = YTKACEPiPGet(YTKACEPiPGet(player, @"activeVideo"), @"selectedAudioFormat");
    id identifier = YTKACEPiPGet(YTKACEPiPGet(format, @"audioTrack"), @"id_p");
    return [identifier isKindOfClass:NSString.class] ? identifier : nil;
}

// AVPlayer picks a track by the device's language. Play the one YouTube's player was playing.
static void YTKACEPiPPickAudio(AVPlayerItem *item, NSString *track) {
    AVMediaSelectionGroup *group = [item.asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicAudible];
    if (track.length == 0 || group.options.count < 2) return;
    const BOOL wantsOriginal = YTKACEAudioChoice::isOriginal({track.UTF8String ?: "", false});
    const std::string wanted = YTKACEAudioChoice::languageTag(track.UTF8String ?: "");
    AVMediaSelectionOption *pick = nil;
    int best = 0;
    for (AVMediaSelectionOption *option in group.options) {
        const BOOL original = [option hasMediaCharacteristic:AVMediaCharacteristicIsOriginalContent] ||
            [option.displayName localizedCaseInsensitiveContainsString:@"original"];
        const std::string tag = YTKACEAudioChoice::languageTag(option.extendedLanguageTag.UTF8String ?: "");
        // Not every stream says which track is the original: then its language decides.
        int score = 0;
        if (original && wantsOriginal) score = 3;
        else if (original) continue;
        else if (tag == wanted) score = 2;
        else if (YTKACEAudioChoice::baseLanguage(tag) == YTKACEAudioChoice::baseLanguage(wanted)) score = 1;
        if (score > best) { best = score; pick = option; }
    }
    YTKACEDebugLog(@"pip", @"audio tracks=%lu wanted=%@ pick=%@", (unsigned long)group.options.count, track,
        pick.displayName ?: @"default");
    if (pick != nil) [item selectMediaOption:pick inMediaSelectionGroup:group];
}

// From iOS 27 AVPlayer turns on captions the system makes from the sound, and they show under
// YTKACE's in PiP. YouTube's player turns them off too.
static void YTKACEPiPTurnOffSystemCaptions(AVPlayerItem *item) {
    AVMediaSelectionGroup *group = [item.asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicLegible];
    if (group == nil) return;
    AVMediaSelectionOption *current = [item.currentMediaSelection selectedMediaOptionInMediaSelectionGroup:group];
    [item selectMediaOption:nil inMediaSelectionGroup:group];
    YTKACEDebugLog(@"pip", @"system captions off, was=%@", current.displayName ?: @"none");
}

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
    if (self.timeObserver != nil) [self.player removeTimeObserver:self.timeObserver];
    self.timeObserver = nil;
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

// YouTube's own PiP: instant, and keeps speed, audio track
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
    self.nativeStarted = NO;
    [self startNative:avpip attempts:8];
    return YES;
}

- (void)startNative:(AVPictureInPictureController *)avpip attempts:(NSInteger)attempts {
    if (avpip.isPictureInPictureActive) self.nativeStarted = YES;
    // It opened and was closed again meanwhile.
    if (self.nativeStarted) return;
    if (avpip == nil || attempts <= 0) return;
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
            // Not if it opened and was closed again within those 2.5 s.
            if (!active && !strongSelf.nativeStarted &&
                UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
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
    self.videoID = YTKACEPiPVideoID(self.youtubePlayer);
    self.audioTrack = YTKACEPiPAudioTrack(self.youtubePlayer);
    NSTimeInterval currentTime = [self currentVideoTime];
    self.startTime = currentTime;
    self.fallbackRate = YTKACECurrentPlaybackRate();
    YTKACEStreamOption *option = [YTKACEStreamResolver
        bestPiPVideoFromPlayerResponse:[self currentPlayerResponse]];
    self.fallbackVolume = 1.0;
    YTKACEDebugLog(@"pip", @"fallback start time=%.1f rate=%.2f stream=%@", currentTime, self.fallbackRate,
        option.qualityLabel ?: (option != nil ? @"?" : @"none"));
    if (option != nil) {
        [self pauseYouTubePlayer];
        self.playerItem = [AVPlayerItem playerItemWithURL:option.URL];
        // Good pitch at speeds other than 1x, as in YouTube.
        self.playerItem.audioTimePitchAlgorithm = AVAudioTimePitchAlgorithmSpectral;
        self.fallbackVolume = YTKACEPiPNormalizedVolume([self currentPlayerResponse]);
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
        YTKACEPiPPickAudio(self.playerItem, self.audioTrack);
        YTKACEPiPTurnOffSystemCaptions(self.playerItem);
        if (!self.polling && !self.controller.isPictureInPictureActive) {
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

// SponsorBlock skips in YouTube's player, which is paused while YTKACE's own plays in PiP, so
// the same segments are checked against this player's time.
- (void)watchSponsorSegments {
    if (self.player == nil || self.timeObserver != nil) return;
    __weak YTKACEPiPCoordinator *weakSelf = self;
    self.timeObserver = [self.player addPeriodicTimeObserverForInterval:CMTimeMakeWithSeconds(0.25, 600)
                                                                  queue:dispatch_get_main_queue()
                                                             usingBlock:^(CMTime time) {
        YTKACEPiPCoordinator *strongSelf = weakSelf;
        const double seconds = CMTimeGetSeconds(time);
        if (strongSelf.player.rate == 0.0f || !isfinite(seconds)) return;
        // Not until it got to where YouTube was.
        if (seconds < strongSelf.startTime - 2.0) return;
        strongSelf.startTime = 0.0;
        YTKACESponsorEvaluatePiP(strongSelf, strongSelf.youtubePlayer, seconds);
    }];
}

// Called by SponsorBlock to skip and to undo a skip.
- (void)seekToTime:(double)time {
    if (self.player == nil) {
        YTKACESponsorSeekActive(time);
        return;
    }
    YTKACEDebugLog(@"pip", @"sponsor seek %.1f -> %.1f", CMTimeGetSeconds(self.player.currentTime), time);
    [self.player seekToTime:CMTimeMakeWithSeconds(time, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
}

// YTKACE's own player would keep going when another video starts. Only the watch page and
// Shorts count: previews in the feed load videos too. Nothing goes back to YouTube's player
// here: it already has the new video.
- (void)closeForVideo:(NSString *)videoID player:(id)player {
    if (self.player == nil) return;
    BOOL page = NO;
    id parent = player;
    for (int depth = 0; parent != nil && depth < 6 && !page; depth++) {
        NSString *name = NSStringFromClass([parent class]);
        page = [name containsString:@"YTWatchViewController"] || [name containsString:@"Reel"] || [name containsString:@"Shorts"];
        parent = YTKACEPiPGet(parent, @"parentViewController");
    }
    const BOOL same = videoID != nil && [videoID isEqualToString:self.videoID];
    YTKACEDebugLog(@"pip", @"video loaded new=%@ pip=%@ page=%d active=%d", videoID, self.videoID, page,
        self.controller.isPictureInPictureActive);
    if (!page || same) return;
    self.youtubePlayer = nil;
    [self hideLoading];
    const BOOL active = self.controller.isPictureInPictureActive;
    AVPictureInPictureController *controller = self.controller;
    [self clearPlayer];
    if (active) [controller stopPictureInPicture];
    else self.controller = nil;
}

- (void)startPiPWithAttempts:(NSInteger)attempts {
    if (!self.polling) return;
    if (self.controller.isPictureInPicturePossible) {
        [self hideLoading];
        self.player.volume = (float)self.fallbackVolume;
        const float rate = self.fallbackRate > 0.0 ? (float)self.fallbackRate : 1.0f;
        if (@available(iOS 16.0, *)) self.player.defaultRate = rate;
        [self.player play];
        self.player.rate = rate;
        YTKACESponsorEvaluatePiP(nil, nil, 0.0);
        [self watchSponsorSegments];
        [self askToStart:self.controller attempts:8];
        return;
    }
    if (attempts <= 0) {
        self.polling = NO;
        [self showError:@"PiP is not available for this video."];
        [self clearPlayer];
        [self resumeYouTubePlayer];
        return;
    }
    // Only for this controller: a second tap while the video loads makes a new one, and the
    // count left from the first would cancel it.
    __weak AVPictureInPictureController *controller = self.controller;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (controller != self.controller) return;
        [self startPiPWithAttempts:attempts - 1];
    });
}

// A controller made just now can say it's ready and ignore the first start without an error
// (seen when there is no stream and PiP shows YouTube's own layer: the button did nothing).
// So it's asked until it opens, as with YouTube's PiP.
- (void)askToStart:(AVPictureInPictureController *)controller attempts:(NSInteger)attempts {
    if (!self.polling || controller == nil || controller != self.controller) return;
    // Already open: asking again would end in the error below and take its player away.
    if (controller.isPictureInPictureActive) {
        self.polling = NO;
        return;
    }
    if (attempts <= 0) {
        YTKACEDebugLog(@"pip", @"fallback never started");
        [self showError:@"PiP failed to start."];
        [self clearPlayer];
        [self resumeYouTubePlayer];
        return;
    }
    [controller startPictureInPicture];
    __weak YTKACEPiPCoordinator *weakSelf = self;
    __weak AVPictureInPictureController *weakController = controller;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf askToStart:weakController attempts:attempts - 1];
    });
}

- (void)pictureInPictureControllerWillStartPictureInPicture:
    (AVPictureInPictureController *)pictureInPictureController {
    if (pictureInPictureController == self.controller) self.polling = NO;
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
    [self hideLoading];
    // Pick up in the app where PiP got to.
    const double time = self.player != nil ? CMTimeGetSeconds(self.player.currentTime) : NAN;
    SEL seek = NSSelectorFromString(@"seekToTime:");
    if (isfinite(time) && time > 0.0 && [self.youtubePlayer respondsToSelector:seek]) {
        ((void (*)(id, SEL, double))objc_msgSend)(self.youtubePlayer, seek, time);
    }
    // Paused in PiP (closing it pauses too) stays paused in the app.
    // With no player of YTKACE's own, the one in PiP is YouTube's.
    AVPlayer *shown = self.player ?: pictureInPictureController.playerLayer.player;
    const BOOL paused = shown != nil && shown.timeControlStatus == AVPlayerTimeControlStatusPaused;
    YTKACEDebugLog(@"pip", @"fallback stop time=%.1f paused=%d", time, paused);
    [self clearPlayer];
    if (paused) self.youtubePlayer = nil;
    else [self resumeYouTubePlayer];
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

// Whether YTKACE's own player is in PiP. YouTube's player is paused then, so its captions stay
// on the line it stopped at. With no stream, PiP shows YouTube's own layer, which goes on
// playing: then YouTube's captions are the right ones.
BOOL YTKACEPiPOwnPlayerActive(void) {
    YTKACEPiPCoordinator *coordinator = YTKACEPiPCoordinator.sharedCoordinator;
    return coordinator.player != nil && coordinator.controller.isPictureInPictureActive;
}

// The captions for YTKACE's own player, from the track YouTube's player has on, timed by this
// player. CC and the track chosen in the paused player still count while PiP plays.
static BOOL YTKACEPiPCaptionsOn(YTKACEPiPCoordinator *coordinator) {
    Class overlayClass = NSClassFromString(@"YTMainAppVideoPlayerOverlayViewController");
    SEL enabled = NSSelectorFromString(@"captionsEnabled");
    for (UIResponder *responder = coordinator.overlay; responder != nil; responder = responder.nextResponder) {
        if (overlayClass == Nil || ![responder isKindOfClass:overlayClass]) continue;
        return ![responder respondsToSelector:enabled] || ((BOOL (*)(id, SEL))objc_msgSend)(responder, enabled);
    }
    return YES;
}

NSString *YTKACEPiPOwnCaptionText(void) {
    YTKACEPiPCoordinator *coordinator = YTKACEPiPCoordinator.sharedCoordinator;
    if (coordinator.player == nil || !YTKACEPiPCaptionsOn(coordinator)) return nil;
    NSString *key = YTKACECaptionTrackURL(YTKACEPiPGet(YTKACEPiPGet(
        coordinator.youtubePlayer ?: [coordinator activeYouTubePlayer], @"activeVideo"), @"activeCaptionTrack")).absoluteString;
    if (key.length == 0) return nil;
    if (![key isEqualToString:coordinator.captionsURL]) {
        coordinator.captionsURL = key;
        coordinator.captionCues = nil;
        __weak YTKACEPiPCoordinator *weakCoordinator = coordinator;
        YTKACEFetchCuesForURL([NSURL URLWithString:key], ^(NSArray<NSDictionary *> *cues) {
            YTKACEPiPCoordinator *strong = weakCoordinator;
            if (![strong.captionsURL isEqualToString:key]) return;
            YTKACEDebugLog(@"pip", @"captions %lu cues", (unsigned long)cues.count);
            strong.captionCues = cues;
            // A failed download is tried again a little later.
            if (cues.count == 0) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if ([weakCoordinator.captionsURL isEqualToString:key]) weakCoordinator.captionsURL = nil;
                });
            }
        });
        return nil;
    }
    const double time = CMTimeGetSeconds(coordinator.player.currentTime);
    if (!isfinite(time)) return nil;
    NSMutableArray<NSString *> *texts = [NSMutableArray array];
    for (NSDictionary *cue in coordinator.captionCues) {
        // Hand-made captions can have the same cue twice at once: once is enough.
        if ([cue[@"start"] doubleValue] <= time && time < [cue[@"end"] doubleValue] &&
            ![texts containsObject:cue[@"text"]]) [texts addObject:cue[@"text"]];
    }
    // Auto-generated cues run into the next one and already hold two lines each:
    // only the newest, or the caption jumps between two and four lines.
    // In a hand-made track two at once are two people talking.
    const BOOL generated = [key rangeOfString:@"kind=asr"].location != NSNotFound;
    const NSUInteger most = generated ? 1 : 2;
    if (texts.count > most) [texts removeObjectsInRange:NSMakeRange(0, texts.count - most)];
    return texts.count != 0 ? [texts componentsJoinedByString:@"\n"] : nil;
}

void YTKACEPiPVideoLoaded(id player, id playbackData) {
    [YTKACEPiPCoordinator.sharedCoordinator closeForVideo:YTKACEPiPVideoID(playbackData) ?: YTKACEPiPVideoID(player)
                                                   player:player];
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
