#import "../../YTKACE.h"
#import "CCSpeedSliderView.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../../UI/Assets.h"
#import "../../UI/OverlayButtonHost.h"
#import "../Downloads/DownloadLog.h"

#import <AVFoundation/AVFoundation.h>
#import <math.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <stdlib.h>
#import <string.h>

static NSMutableDictionary<NSString *, NSNumber *> *YTKACEMaximumRateOriginals;

static NSString * const YTKACELastRateKey = @"YTKACE.Preference.Player.SavedRate";
static NSString * const YTKACEStartRateKey = @"YTKACE.Preference.Player.StartRate";
static NSString * const YTKACELegacyRateKey = @"YTKACE.Preference.Player.DefaultRate";
static NSString * const YTKACELegacyModeKey =
    @"YTKACE.Preference.Player.DefaultRateMode";

static NSString * const YTKACECustomRateKey = @"YTKACE.Preference.Player.CustomRate";
static NSString * const YTKACEShortsRateKey = @"YTKACE.Preference.Shorts.PlaybackRate";

static const double YTKACERateFollowApp = 0.0;
static const double YTKACERateReuseLast = -1.0;
static const double YTKACERateUseCustom = -2.0;
static const double YTKACERateFloor = 0.25;
static const double YTKACERateCeiling = 5.0;

static BOOL YTKACERateIsUsable(double rate) {
    return isfinite(rate) && rate >= YTKACERateFloor && rate <= YTKACERateCeiling;
}

static double YTKACELastPlayedRate(void) {
    double rate = [NSUserDefaults.standardUserDefaults doubleForKey:YTKACELastRateKey];
    return YTKACERateIsUsable(rate) ? rate : 0.0;
}

static NSString * const YTKACERateMigratedKey =
    @"YTKACE.Preference.Player.StartRateMigrated";

static double YTKACEConfiguredStartRate(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([defaults boolForKey:YTKACERateMigratedKey]) {
        return [defaults doubleForKey:YTKACEStartRateKey];
    }
    [defaults setBool:YES forKey:YTKACERateMigratedKey];
    double migrated = YTKACERateFollowApp;
    switch ([defaults integerForKey:YTKACELegacyModeKey]) {
        case 1:
            migrated = YTKACERateReuseLast;
            break;
        case 2: {
            double legacy = [defaults doubleForKey:YTKACELegacyRateKey];
            if (YTKACERateIsUsable(legacy)) {
                [defaults setDouble:legacy forKey:YTKACECustomRateKey];
                migrated = YTKACERateUseCustom;
            }
            break;
        }
        default:
            break;
    }
    [defaults setDouble:migrated forKey:YTKACEStartRateKey];
    return migrated;
}

static double YTKACEShortsRate(void) {
    const double rate =
        [NSUserDefaults.standardUserDefaults doubleForKey:YTKACEShortsRateKey];
    return YTKACERateIsUsable(rate) ? rate : 0.0;
}

static BOOL YTKACESourceUsesShortsRate(id source) {
    return YTKACEShortsRate() > 0.0 && source != nil && YTKACEPlayerIsShorts(source);
}

double YTKACEStartPlaybackRate(void) {
    const double configured = YTKACEConfiguredStartRate();
    if (configured == YTKACERateReuseLast) {
        const double last = YTKACELastPlayedRate();
        return last > 0.0 ? last : 1.0;
    }
    if (configured == YTKACERateUseCustom) {
        const double custom =
            [NSUserDefaults.standardUserDefaults doubleForKey:YTKACECustomRateKey];
        return YTKACERateIsUsable(custom) ? custom : 1.0;
    }
    return YTKACERateIsUsable(configured) ? configured : 1.0;
}

static id YTKACESpeedValue(id object, NSString *name);

// YouTube's ID for one playback. Opening the same video again gets a new one.
static NSString *YTKACEPlaybackNonce(id source) {
    id data = YTKACESpeedValue(YTKACESpeedValue(source, @"activeVideo"), @"videoData");
    id nonce = YTKACESpeedValue(data, @"CPN");
    if (![nonce isKindOfClass:NSString.class]) nonce = YTKACESpeedValue(nonce, @"value");
    return [nonce isKindOfClass:NSString.class] ? nonce : nil;
}

// Ads always play at 1x and ignore speed changes.
static BOOL YTKACESourceTakesRate(id source) {
    id video = YTKACESpeedValue(source, @"activeVideo");
    SEL selector = NSSelectorFromString(@"supportsChangingPlaybackRate");
    if (![video respondsToSelector:selector]) return YES;
    // Read only if it really is a BOOL.
    const char *type = [video methodSignatureForSelector:selector].methodReturnType;
    if (type == NULL || (type[0] != 'B' && type[0] != 'c')) return YES;
    return ((BOOL (*)(id, SEL))objc_msgSend)(video, selector);
}

static const NSInteger YTKACEStartRateAttempts = 10;
static const NSTimeInterval YTKACEStartRateInterval = 0.5;

static BOOL YTKACESpeedMenuStyle(void) {
    return [YTKACEPreferenceObject(@"YTKACE.Preference.Player.SpeedButtonStyle") integerValue] == 1;
}

static BOOL YTKACERateCeilingRaised(void) {
    return YES;
}

static BOOL YTKACEDeliverRate(id target, NSString *name, double rate) {
    SEL selector = NSSelectorFromString(name);
    if (![target respondsToSelector:selector]) return NO;
    NSMethodSignature *signature = [target methodSignatureForSelector:selector];
    if (signature == nil || signature.numberOfArguments != 3) return NO;

    NSInvocation *call = [NSInvocation invocationWithMethodSignature:signature];
    call.target = target;
    call.selector = selector;

    const long long scaled = llround(rate * 100.0);
    switch ([signature getArgumentTypeAtIndex:2][0]) {
        case 'd': {
            double value = rate;
            [call setArgument:&value atIndex:2];
            break;
        }
        case 'f': {
            float value = (float)rate;
            [call setArgument:&value atIndex:2];
            break;
        }
        case '@': {
            id value = @(rate);
            [call setArgument:&value atIndex:2];
            break;
        }
        case 'c': case 'C': {
            char value = (char)scaled;
            [call setArgument:&value atIndex:2];
            break;
        }
        case 's': case 'S': {
            short value = (short)scaled;
            [call setArgument:&value atIndex:2];
            break;
        }
        case 'i': case 'I': {
            int value = (int)scaled;
            [call setArgument:&value atIndex:2];
            break;
        }
        case 'l': case 'L': case 'q': case 'Q': {
            long long value = scaled;
            [call setArgument:&value atIndex:2];
            break;
        }
        default:
            return NO;
    }
    [call invoke];
    return YES;
}

static NSString *YTKACESpeedText(double rate) {
    if (fabs(rate - round(rate)) < 0.001) {
        return [NSString stringWithFormat:@"%.0fx", rate];
    }
    if (fabs(rate * 2.0 - round(rate * 2.0)) < 0.001) {
        return [NSString stringWithFormat:@"%.1fx", rate];
    }
    return [NSString stringWithFormat:@"%.2fx", rate];
}

UIImage *YTKACESpeedButtonImage(BOOL plus) {
    CGSize size = CGSizeMake(22.0, 22.0);
    UIGraphicsBeginImageContextWithOptions(size, NO, 0.0);
    CGContextRef context = UIGraphicsGetCurrentContext();
    CGContextSetStrokeColorWithColor(context, UIColor.whiteColor.CGColor);
    CGContextSetLineWidth(context, 2.0);
    CGContextAddEllipseInRect(context, CGRectInset((CGRect){CGPointZero, size}, 1.5, 1.5));
    CGContextMoveToPoint(context, 6.5, 11.0);
    CGContextAddLineToPoint(context, 15.5, 11.0);
    if (plus) {
        CGContextMoveToPoint(context, 11.0, 6.5);
        CGContextAddLineToPoint(context, 11.0, 15.5);
    }
    CGContextStrokePath(context);
    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

// System buttons crossfade title changes, which made fast +/- taps feel laggy.
static void YTKACESetSpeedTitle(UIButton *button, NSString *title) {
    if (button == nil || [title isEqualToString:[button titleForState:UIControlStateNormal]]) return;
    [UIView performWithoutAnimation:^{
        [button setTitle:title forState:UIControlStateNormal];
        [button layoutIfNeeded];
    }];
    YTKACEOverlayButtonResized(button);
}

@interface YTKACESpeedCoordinator : NSObject
+ (instancetype)sharedCoordinator;
@property(nonatomic, weak) UIView *overlay;
@property(nonatomic, weak) UIButton *valueButton;
@property(nonatomic, weak) id rateSource;
@property(nonatomic, copy) NSString *primedVideo;
@property(nonatomic, copy) NSString *primedNonce;
// The start speed still being applied (0 when done), and the speed it replaces.
@property(nonatomic, assign) double pendingRate;
@property(nonatomic, assign) double pendingFromRate;
@property(nonatomic, assign) NSInteger pendingAttempts;
@property(nonatomic, assign) NSTimeInterval pendingTime;
// The speed a video stayed at when it wouldn't take the start speed.
@property(nonatomic, assign) double refusedRate;
@property(nonatomic, assign) double observedRate;
@property(nonatomic, readonly) double currentRate;
- (void)decrease;
- (void)increase;
- (void)reset;
- (void)valueTapped:(UIButton *)sender;
- (void)valueHeld:(UILongPressGestureRecognizer *)recognizer;
- (BOOL)openSpeedMenuFrom:(UIButton *)sender;
@end

@implementation YTKACESpeedCoordinator

+ (instancetype)sharedCoordinator {
    static YTKACESpeedCoordinator *coordinator;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        coordinator = [YTKACESpeedCoordinator new];
    });
    return coordinator;
}

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _observedRate = 0.0;
        [NSNotificationCenter.defaultCenter
            addObserver:self
               selector:@selector(playbackTimeChanged:)
                   name:@"YTKACEPlaybackTimeDidChange"
                 object:nil];
        [NSNotificationCenter.defaultCenter
            addObserver:self
               selector:@selector(preferencesChanged:)
                   name:YTKACEPreferencesDidChangeNotification
                 object:nil];
    }
    return self;
}

- (double)rateFromObject:(id)object depth:(NSUInteger)depth {
    if (object == nil || depth > 2) {
        return 0.0;
    }
    for (NSString *name in @[@"playbackRate", @"currentPlaybackRate", @"rate"]) {
        SEL selector = NSSelectorFromString(name);
        NSMethodSignature *signature = [object methodSignatureForSelector:selector];
        if (![object respondsToSelector:selector] || signature == nil) {
            continue;
        }
        const char *type = signature.methodReturnType;
        double rate = 0.0;
        if (type[0] == 'd') {
            rate = ((double (*)(id, SEL))objc_msgSend)(object, selector);
        } else if (type[0] == 'f') {
            rate = ((float (*)(id, SEL))objc_msgSend)(object, selector);
        } else if (strchr("cislqCISLQ", type[0]) != NULL) {
            rate = ((NSInteger (*)(id, SEL))objc_msgSend)(object, selector);
        } else if (type[0] == '@') {
            id value = ((id (*)(id, SEL))objc_msgSend)(object, selector);
            if ([value respondsToSelector:@selector(doubleValue)]) {
                rate = [value doubleValue];
            }
        }
        if (isfinite(rate) && rate >= 0.25 && rate <= 5.0) {
            return rate;
        }
    }
    for (NSString *name in @[@"eventsDelegate", @"playbackController",
                              @"playerController", @"player"]) {
        SEL selector = NSSelectorFromString(name);
        if (![object respondsToSelector:selector]) {
            continue;
        }
        id child = ((id (*)(id, SEL))objc_msgSend)(object, selector);
        if (child == object) {
            continue;
        }
        double rate = [self rateFromObject:child depth:depth + 1];
        if (rate >= 0.25) {
            return rate;
        }
    }
    return 0.0;
}

- (NSString *)identifierForSource:(id)source {
    NSString *resolved = nil;
    for (NSString *probe in @[@"currentVideoID", @"videoID", @"videoId"]) {
        SEL selector = NSSelectorFromString(probe);
        if (![source respondsToSelector:selector]) continue;
        id candidate = ((id (*)(id, SEL))objc_msgSend)(source, selector);
        if (![candidate isKindOfClass:NSString.class]) continue;
        if ([candidate length] == 0) continue;
        resolved = candidate;
        break;
    }
    return resolved.length != 0 ? resolved : YTKACELastVideoID();
}

- (BOOL)primeStartRateForSource:(id)source {
    NSString *identifier = [self identifierForSource:source];
    if (identifier.length == 0) return NO;
    NSString *nonce = YTKACEPlaybackNonce(source);
    const double playing = [self rateFromObject:source depth:0];
    if ([self.primedVideo isEqualToString:identifier]) {
        // The same video again: opened again if its speed was reset, looping if not.
        // One that didn't take the start speed before gets another try.
        const BOOL reopened = nonce != nil && self.primedNonce != nil &&
            ![nonce isEqualToString:self.primedNonce] &&
            (self.refusedRate > 0.0 || fabs(playing - self.observedRate) >= 0.01);
        if (nonce != nil) self.primedNonce = nonce;
        if (!reopened) return [self sendPendingRateToSource:source];
    }
    self.primedVideo = identifier;
    self.primedNonce = nonce;
    self.pendingRate = 0.0;
    self.refusedRate = 0.0;

    const double target = YTKACESourceUsesShortsRate(source)
        ? YTKACEShortsRate() : YTKACEStartPlaybackRate();
    if (!YTKACERateIsUsable(target)) return NO;
    if (fabs(playing - target) < 0.01) return NO;

    self.pendingRate = target;
    self.pendingFromRate = playing;
    self.pendingAttempts = 0;
    return [self sendPendingRateToSource:source];
}

// YouTube drops speed changes without an error while a video is still
// starting, so send the start speed again until the video plays at it.
- (BOOL)sendPendingRateToSource:(id)source {
    const double target = self.pendingRate;
    if (target <= 0.0) return NO;
    const double playing = [self rateFromObject:source depth:0];
    // The speed can't always be read while a video is starting.
    const BOOL readable = playing >= YTKACERateFloor;
    if (readable && self.pendingFromRate < YTKACERateFloor) self.pendingFromRate = playing;
    if (readable && (fabs(playing - target) < 0.01 || fabs(playing - self.pendingFromRate) >= 0.01)) {
        // It took, or the user picked another speed first.
        self.pendingRate = 0.0;
        return NO;
    }
    const NSTimeInterval now = CACurrentMediaTime();
    if (self.pendingAttempts > 0 && now - self.pendingTime < YTKACEStartRateInterval) return YES;
    if (self.pendingAttempts >= YTKACEStartRateAttempts) {
        self.pendingRate = 0.0;
        // If the speed still can't be read, it most likely stayed at the speed it started at.
        self.refusedRate = readable ? playing
            : (self.pendingFromRate >= YTKACERateFloor ? self.pendingFromRate : 1.0);
        return NO;
    }
    self.pendingAttempts++;
    self.pendingTime = now;
    // Without a readable speed there's nothing to check against, so send it only once.
    if (!readable && self.pendingAttempts > 1) return YES;
    // The last laid out overlay can be another player's, so the video's own player goes first.
    if (![self applyRate:target toObject:source depth:0]) {
        [self applyRate:target toObject:self.eventsDelegate depth:0];
    }
    self.observedRate = target;
    YTKACESetSpeedTitle(self.valueButton, YTKACESpeedText(target));
    return YES;
}

- (void)preferencesChanged:(NSNotification *)notification {
    NSString *key = notification.userInfo[@"key"];
    if (![key isEqualToString:YTKACEStartRateKey] &&
        ![key isEqualToString:YTKACELegacyRateKey] &&
        ![key isEqualToString:YTKACELegacyModeKey] &&
        ![key isEqualToString:YTKACEShortsRateKey]) {
        return;
    }
    self.primedVideo = nil;
    id source = self.rateSource;
    if ([self rateFromObject:source depth:0] >= 0.25) {
        [self primeStartRateForSource:source];
    }
}

- (void)playbackTimeChanged:(NSNotification *)notification {
    self.rateSource = notification.object;
    if (!YTKACESourceTakesRate(notification.object)) return;
    if ([self primeStartRateForSource:notification.object]) {
        return;
    }
    double rate = [self rateFromObject:notification.object depth:0];
    if (rate < 0.25) {
        AVPlayer *player = self.activePlayer;
        if (player.rate >= 0.25f) {
            rate = player.rate;
        }
    }
    if (rate < 0.25 || rate > 5.0) {
        return;
    }
    self.observedRate = rate;
    if (self.refusedRate > 0.0 && fabs(rate - self.refusedRate) >= 0.01) self.refusedRate = 0.0;
    if (self.refusedRate <= 0.0 && !YTKACESourceUsesShortsRate(notification.object)) {
        [NSUserDefaults.standardUserDefaults setFloat:(float)rate
                                               forKey:YTKACELastRateKey];
    }
    YTKACESetSpeedTitle(self.valueButton, YTKACESpeedText(rate));
    YTKACECCSliderSyncRate(rate);
}

- (id)eventsDelegate {
    SEL selector = NSSelectorFromString(@"eventsDelegate");
    if ([self.overlay respondsToSelector:selector]) {
        return ((id (*)(id, SEL))objc_msgSend)(self.overlay, selector);
    }
    return nil;
}

- (double)currentRate {
    if (isfinite(self.observedRate) && self.observedRate >= 0.25 &&
        self.observedRate <= 5.0) {
        return self.observedRate;
    }
    double saved = YTKACELastPlayedRate();
    return saved >= 0.25 ? saved : 1.0;
}

- (AVPlayer *)activePlayerInLayer:(CALayer *)layer {
    if ([layer isKindOfClass:AVPlayerLayer.class]) {
        AVPlayer *player = ((AVPlayerLayer *)layer).player;
        if (player != nil) {
            return player;
        }
    }
    for (CALayer *child in layer.sublayers) {
        AVPlayer *player = [self activePlayerInLayer:child];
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
    return [self activePlayerInLayer:root.layer];
}

- (BOOL)applyRate:(double)rate toObject:(id)object depth:(NSUInteger)depth {
    if (object == nil || depth > 2) {
        return NO;
    }
    if (YTKACEDeliverRate(object, @"setPlaybackRate:", rate)) {
        return YES;
    }
    if (depth == 0 && YTKACEDeliverRate(object, @"setRate:", rate)) {
        return YES;
    }
    for (NSString *name in @[@"eventsDelegate", @"playbackController",
                              @"playerController"]) {
        SEL selector = NSSelectorFromString(name);
        if (![object respondsToSelector:selector]) {
            continue;
        }
        id child = ((id (*)(id, SEL))objc_msgSend)(object, selector);
        if (child == object) {
            continue;
        }
        if ([self applyRate:rate toObject:child depth:depth + 1]) {
            return YES;
        }
    }
    return NO;
}

- (void)setRate:(double)rate {
    rate = MIN(5.0, MAX(0.25, rate));
    self.pendingRate = 0.0;
    self.refusedRate = 0.0;
    if (![self applyRate:rate toObject:self.eventsDelegate depth:0]) {
        [self applyRate:rate toObject:self.rateSource depth:0];
    }
    if (!YTKACESourceUsesShortsRate(self.rateSource)) {
        [NSUserDefaults.standardUserDefaults setFloat:(float)rate
                                               forKey:YTKACELastRateKey];
    }
    self.observedRate = rate;
    YTKACESetSpeedTitle(self.valueButton, YTKACESpeedText(rate));
    YTKACECCSliderSyncRate(rate);
}

- (void)decrease {
    [self setRate:(ceil(self.currentRate * 4.0 - 0.001) - 1.0) / 4.0];
}

- (void)increase {
    [self setRate:(floor(self.currentRate * 4.0 + 0.001) + 1.0) / 4.0];
}

- (void)reset {
    [self setRate:1.0];
}

- (void)valueTapped:(UIButton *)sender {
    if (!YTKACESpeedMenuStyle() || ![self openSpeedMenuFrom:sender]) {
        [self reset];
    }
}

// Holding the number opens YouTube's speed menu in either style.
- (void)valueHeld:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) return;
    UIButton *button = [recognizer.view isKindOfClass:UIButton.class] ? (UIButton *)recognizer.view : nil;
    button.highlighted = NO;
    [button cancelTrackingWithEvent:nil];
    [[UIImpactFeedbackGenerator.alloc initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    [self openSpeedMenuFrom:button];
}

- (BOOL)openSpeedMenuFrom:(UIButton *)sender {
    SEL open = NSSelectorFromString(@"didPressVarispeed:");
    // start from the tapped button: the last laid out overlay can be another player's
    for (UIResponder *responder = sender.window != nil ? (UIResponder *)sender : self.overlay; responder != nil;
         responder = responder.nextResponder) {
        if ([responder respondsToSelector:open]) {
            ((void (*)(id, SEL, id))objc_msgSend)(responder, open, sender);
            return YES;
        }
    }
    return NO;
}

@end

double YTKACECurrentPlaybackRate(void) {
    return [YTKACESpeedCoordinator sharedCoordinator].currentRate;
}

void YTKACEApplySpeedRateFromSlider(double rate, UIView *overlay) {
    YTKACESpeedCoordinator *coordinator = [YTKACESpeedCoordinator sharedCoordinator];
    if (overlay != nil) {
        coordinator.overlay = overlay;
    }
    [coordinator setRate:rate];
}

static IMP YTKACEMaximumOriginal(id receiver, SEL selector) {
    NSString *key = [NSString stringWithFormat:@"%@|%@",
        NSStringFromClass([receiver class]), NSStringFromSelector(selector)];
    return (IMP)(uintptr_t)YTKACEMaximumRateOriginals[key].unsignedLongLongValue;
}

static double YTKACEMaximumPlaybackRateDouble(id receiver, SEL selector) {
    if (YTKACERateCeilingRaised()) {
        return 5.0;
    }
    IMP original = YTKACEMaximumOriginal(receiver, selector);
    return original == NULL
        ? 2.0
        : ((double (*)(id, SEL))original)(receiver, selector);
}

static float YTKACEMaximumPlaybackRateFloat(id receiver, SEL selector) {
    if (YTKACERateCeilingRaised()) {
        return 5.0f;
    }
    IMP original = YTKACEMaximumOriginal(receiver, selector);
    return original == NULL
        ? 2.0f
        : ((float (*)(id, SEL))original)(receiver, selector);
}

static NSInteger YTKACEMaximumPlaybackRateInteger(id receiver, SEL selector) {
    if (YTKACERateCeilingRaised()) {
        return 500;
    }
    IMP original = YTKACEMaximumOriginal(receiver, selector);
    return original == NULL
        ? 2
        : ((NSInteger (*)(id, SEL))original)(receiver, selector);
}

static NSUInteger YTKACEMaximumPlaybackRateUnsigned(id receiver, SEL selector) {
    if (YTKACERateCeilingRaised()) {
        return 500;
    }
    IMP original = YTKACEMaximumOriginal(receiver, selector);
    return original == NULL
        ? 2
        : ((NSUInteger (*)(id, SEL))original)(receiver, selector);
}

static void YTKACEInstallMaximumRateHook(NSString *className,
                                         NSString *selectorName) {
    Class cls = NSClassFromString(className);
    Method method = class_getInstanceMethod(
        cls,
        NSSelectorFromString(selectorName)
    );
    if (method == NULL) {
        return;
    }
    char returnType[16] = {};
    method_getReturnType(method, returnType, sizeof(returnType));
    IMP replacement = NULL;
    if (strcmp(returnType, @encode(float)) == 0) {
        replacement = (IMP)YTKACEMaximumPlaybackRateFloat;
    } else if (strcmp(returnType, @encode(double)) == 0) {
        replacement = (IMP)YTKACEMaximumPlaybackRateDouble;
    } else if (strcmp(returnType, @encode(NSInteger)) == 0 ||
               strcmp(returnType, @encode(int)) == 0) {
        replacement = (IMP)YTKACEMaximumPlaybackRateInteger;
    } else if (strcmp(returnType, @encode(NSUInteger)) == 0 ||
               strcmp(returnType, @encode(unsigned int)) == 0) {
        replacement = (IMP)YTKACEMaximumPlaybackRateUnsigned;
    }
    if (replacement != NULL) {
        IMP original = NULL;
        if (YTKACEInstallInstanceHook(className,
                                      selectorName,
                                      replacement,
                                      &original)) {
            NSString *key = [NSString stringWithFormat:@"%@|%@",
                className, selectorName];
            YTKACEMaximumRateOriginals[key] = @((uintptr_t)original);
        }
    }
}

static void YTKACEInstallMaximumRateHooks(void) {
    YTKACEMaximumRateOriginals = [NSMutableDictionary dictionary];
    for (NSString *name in YTKACEAppClassNames()) {
        BOOL candidate = [name containsString:@"GranularVariableSpeedConfig"] ||
            [name containsString:@"PlayerHotConfig"];
        if (!candidate) {
            continue;
        }
        Class cls = NSClassFromString(name);
        if (cls == Nil) {
            continue;
        }
        for (NSString *selector in @[@"maximumPlaybackRate", @"maxPlaybackRate"]) {
            if (class_getInstanceMethod(cls,
                                        NSSelectorFromString(selector)) != NULL) {
                YTKACEInstallMaximumRateHook(name, selector);
            }
        }
    }

}

static NSString *const YTKACEHoldSpeedKey =
    @"YTKACE.Preference.Player.HoldSpeedEnabled";
static NSString *const YTKACEHoldSpeedRateKey =
    @"YTKACE.Preference.Player.HoldSpeedRate";


static IMP OriginalSpeedmasterActivated;
static IMP OriginalSpeedmasterLongPress;

static double YTKACEHoldPreviousRate;
static BOOL YTKACEHoldOverrideActive;
static BOOL YTKACEHoldPillActive;

// Holding for speed: other player gestures (swipe to seek) stay off.
BOOL YTKACEHoldSpeedActive(void) {
    return YTKACEHoldPillActive;
}
// Swiping up or down while holding changes the hold speed by 0.25x steps.
static double YTKACEHoldCurrentRate;
static CGFloat YTKACEHoldStartY;
static __weak id YTKACEHoldPillNode;
static NSDictionary *YTKACEHoldPillAttributes;
static NSString *YTKACEHoldPillOriginalText;
static IMP OriginalTextNodeSetAttributedText;
static const CGFloat YTKACEHoldStepDistance = 30.0;

static void YTKACERestoreHoldRate(void);
static NSString *YTKACEWithPillMarks(NSString *original, NSString *speed);

static void YTKACEApplyHoldRate(NSString *source) {
    const BOOL on = YTKACEFeatureEnabled(YTKACEHoldSpeedKey);
    const double stored =
        [YTKACEPreferenceObject(YTKACEHoldSpeedRateKey) doubleValue];
    (void)source;
    if (!on || stored < 0.25 || stored > 5.0) return;
    if (!YTKACEHoldOverrideActive) {
        const double base = [YTKACESpeedCoordinator sharedCoordinator].currentRate;
        YTKACEHoldPreviousRate =
            (base >= 0.25 && base <= 5.0) ? base : 1.0;
        YTKACEHoldOverrideActive = YES;
    }
    YTKACEHoldCurrentRate = stored;
    dispatch_async(dispatch_get_main_queue(), ^{
        [[YTKACESpeedCoordinator sharedCoordinator] setRate:stored];
    });
}

static void YTKACEHoldSwipeChanged(UILongPressGestureRecognizer *recognizer) {
    if (!YTKACEHoldOverrideActive || YTKACEHoldCurrentRate <= 0.0 ||
        !YTKACEFeatureEnabled(@"YTKACE.Preference.Player.HoldSpeedSwipe")) return;
    const double stored = [YTKACEPreferenceObject(YTKACEHoldSpeedRateKey) doubleValue];
    const CGFloat rise = YTKACEHoldStartY - [recognizer locationInView:recognizer.view].y;
    const double steps = rise >= 0 ? floor(rise / YTKACEHoldStepDistance) : ceil(rise / YTKACEHoldStepDistance);
    const double rate = MIN(5.0, MAX(0.25, stored + steps * 0.25));
    if (fabs(rate - YTKACEHoldCurrentRate) < 0.001) return;
    YTKACEHoldCurrentRate = rate;
    [[UISelectionFeedbackGenerator new] selectionChanged];
    [[YTKACESpeedCoordinator sharedCoordinator] setRate:rate];
    id node = YTKACEHoldPillNode;
    // The pill resizes right away but its text draws in the background, so
    // one frame shows the new size with the old text. Draw them together.
    SEL async = NSSelectorFromString(@"setDisplaysAsynchronously:");
    SEL parent = NSSelectorFromString(@"supernode");
    id current = node;
    for (int level = 0; current != nil && level < 3; level++) {
        if ([current respondsToSelector:async]) ((void (*)(id, SEL, BOOL))objc_msgSend)(current, async, NO);
        current = [current respondsToSelector:parent] ? ((id (*)(id, SEL))objc_msgSend)(current, parent) : nil;
    }
    if (node != nil && OriginalTextNodeSetAttributedText != NULL) {
        NSAttributedString *text = [[NSAttributedString alloc]
            initWithString:YTKACEWithPillMarks(YTKACEHoldPillOriginalText ?: @"", YTKACESpeedText(rate))
                attributes:YTKACEHoldPillAttributes ?: @{}];
        ((void (*)(id, SEL, id))OriginalTextNodeSetAttributedText)(
            node, NSSelectorFromString(@"setAttributedText:"), text);
    }
}

static void YTKACERestoreHoldRate(void) {
    if (!YTKACEHoldOverrideActive) return;
    YTKACEHoldOverrideActive = NO;
    YTKACEHoldCurrentRate = 0.0;
    YTKACEHoldPillNode = nil;
    YTKACEHoldPillOriginalText = nil;
    const double previous = YTKACEHoldPreviousRate;
    YTKACEHoldPreviousRate = 0.0;
    if (previous < 0.25 || previous > 5.0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [[YTKACESpeedCoordinator sharedCoordinator] setRate:previous];
    });
}

// Lock Hold Speed: the speed you let go at stays, YouTube's own 2x or a
// custom one. YouTube puts its rate back as the hold ends, so this goes on
// after it.
static void YTKACEEndHold(void) {
    if (!YTKACEFeatureEnabled(@"YTKACE.Preference.Player.HoldSpeedLock")) {
        YTKACERestoreHoldRate();
        return;
    }
    double locked = YTKACEHoldCurrentRate;
    if (locked <= 0.0 && YTKACEFeatureEnabled(YTKACEHoldSpeedKey)) {
        locked = [YTKACEPreferenceObject(YTKACEHoldSpeedRateKey) doubleValue];
    }
    if (locked <= 0.0) locked = 2.0;
    YTKACEHoldOverrideActive = NO;
    YTKACEHoldCurrentRate = 0.0;
    YTKACEHoldPillNode = nil;
    YTKACEHoldPillOriginalText = nil;
    YTKACEHoldPreviousRate = 0.0;
    if (locked < 0.25 || locked > 5.0) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [[YTKACESpeedCoordinator sharedCoordinator] setRate:locked];
    });
}

static void YTKACESpeedmasterActivated(id receiver, SEL selector, BOOL active) {
    if (active) YTKACEHoldPillActive = YES;
    if (OriginalSpeedmasterActivated != NULL) {
        ((void (*)(id, SEL, BOOL))OriginalSpeedmasterActivated)(receiver,
                                                                selector, active);
    }
    if (!active) {
        BOOL wasHolding = YTKACEHoldPillActive;
        YTKACEHoldPillActive = NO;
        if (wasHolding) YTKACEEndHold();
        else YTKACERestoreHoldRate();
        return;
    }
    YTKACEApplyHoldRate(@"activated");
}

static void YTKACESpeedmasterLongPress(id receiver, SEL selector,
                                       UILongPressGestureRecognizer *recognizer) {
    static NSHashTable<UIGestureRecognizer *> *suppressed;
    if (suppressed == nil) suppressed = [NSHashTable weakObjectsHashTable];
    if (YTKACECCSliderActive() && recognizer != nil) {
        if (recognizer.state == UIGestureRecognizerStateBegan && recognizer.view.window != nil &&
            YTKACECCSliderContainsWindowPoint([recognizer locationInView:recognizer.view.window])) {
            [suppressed addObject:recognizer];
            return;
        }
        if ([suppressed containsObject:recognizer]) {
            if (recognizer.state == UIGestureRecognizerStateEnded ||
                recognizer.state == UIGestureRecognizerStateCancelled ||
                recognizer.state == UIGestureRecognizerStateFailed) {
                [suppressed removeObject:recognizer];
            }
            return;
        }
    }
    if (recognizer.state == UIGestureRecognizerStateBegan) YTKACEHoldPillActive = YES;
    if (OriginalSpeedmasterLongPress != NULL) {
        ((void (*)(id, SEL, id))OriginalSpeedmasterLongPress)(receiver, selector,
                                                              recognizer);
    }
    if (recognizer.state == UIGestureRecognizerStateBegan) {
        YTKACEHoldStartY = [recognizer locationInView:recognizer.view].y;
        YTKACEApplyHoldRate(@"longpress");
        return;
    }
    if (recognizer.state == UIGestureRecognizerStateChanged) {
        YTKACEHoldSwipeChanged(recognizer);
        return;
    }
    if (recognizer.state == UIGestureRecognizerStateEnded ||
        recognizer.state == UIGestureRecognizerStateCancelled ||
        recognizer.state == UIGestureRecognizerStateFailed) {
        BOOL wasHolding = YTKACEHoldPillActive;
        YTKACEHoldPillActive = NO;
        if (wasHolding) YTKACEEndHold();
        else YTKACERestoreHoldRate();
    }
}

// Right-to-left languages wrap the pill's "2x" in invisible direction marks.
static NSCharacterSet *YTKACEBidiMarks(void) {
    static NSCharacterSet *marks;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        marks = [NSCharacterSet characterSetWithCharactersInString:
            @"\u200E\u200F\u202A\u202B\u202C\u202D\u202E\u2066\u2067\u2068\u2069\u061C"];
    });
    return marks;
}

// The same marks around a new speed text, so the pill keeps its direction.
static NSString *YTKACEWithPillMarks(NSString *original, NSString *speed) {
    NSCharacterSet *marks = YTKACEBidiMarks();
    NSUInteger start = 0, end = original.length;
    while (start < end && [marks characterIsMember:[original characterAtIndex:start]]) start++;
    while (end > start && [marks characterIsMember:[original characterAtIndex:end - 1]]) end--;
    return [NSString stringWithFormat:@"%@%@%@", [original substringToIndex:start], speed,
                                      [original substringFromIndex:end]];
}

static BOOL YTKACELooksLikeSpeedPill(NSString *text) {
    text = [text stringByTrimmingCharactersInSet:YTKACEBidiMarks()];
    if (text.length < 2 || ![text hasSuffix:@"x"]) return NO;
    NSString *number = [text substringToIndex:text.length - 1];
    NSCharacterSet *allowed =
        [NSCharacterSet characterSetWithCharactersInString:@"0123456789.,"];
    return [number stringByTrimmingCharactersInSet:allowed].length == 0;
}

static void YTKACETextNodeSetAttributedText(id receiver, SEL selector,
                                            NSAttributedString *value) {
    value = YTKACEQueuePremiumText(value) ?: value;
    NSAttributedString *replacement = YTKACEDislikeMetaText(receiver,
        YTKACESubtitleWithoutProductCount(receiver, value));
    NSString *text = [value isKindOfClass:NSAttributedString.class]
        ? value.string : nil;
    if (text.length != 0 && YTKACEHoldPillActive &&
        YTKACEFeatureEnabled(YTKACEHoldSpeedKey) && YTKACELooksLikeSpeedPill(text)) {
        const double stored = YTKACEHoldCurrentRate > 0.0 ? YTKACEHoldCurrentRate :
            [YTKACEPreferenceObject(YTKACEHoldSpeedRateKey) doubleValue];
        NSString *wanted = YTKACEWithPillMarks(text, YTKACESpeedText(stored));
        YTKACEHoldPillOriginalText = [text copy];
        NSDictionary *attributes = value.length != 0
            ? [value attributesAtIndex:0 effectiveRange:NULL] : @{};
        YTKACEHoldPillNode = receiver;
        YTKACEHoldPillAttributes = attributes;
        if (stored >= 0.25 && stored <= 5.0 && ![text isEqualToString:wanted]) {
            replacement = [[NSAttributedString alloc] initWithString:wanted
                                                          attributes:attributes];
        }
    }
    if (OriginalTextNodeSetAttributedText != NULL) {
        ((void (*)(id, SEL, id))OriginalTextNodeSetAttributedText)(
            receiver, selector, replacement);
    }
}

// YouTube turns hold for speed off while the video is already at 2x. With a
// custom hold speed that rule doesn't apply, so keep only its other checks.
static IMP OriginalSpeedmasterEligible;

static BOOL YTKACESpeedmasterEligible(id receiver, SEL selector) {
    // Turn Off Hold to Speed Up: holding the video does nothing.
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Player.HoldSpeedOff")) return NO;
    const BOOL eligible = ((BOOL (*)(id, SEL))OriginalSpeedmasterEligible)(receiver, selector);
    if (eligible || !YTKACEFeatureEnabled(YTKACEHoldSpeedKey)) return eligible;
    SEL videoDataSelector = NSSelectorFromString(@"videoData");
    SEL videoTypeSelector = NSSelectorFromString(@"videoType");
    SEL stateSelector = NSSelectorFromString(@"playerState");
    Ivar videoIvar = class_getInstanceVariable(object_getClass(receiver), "_currentSingleVideoObservable");
    id video = videoIvar != NULL ? object_getIvar(receiver, videoIvar) : nil;
    if (![receiver respondsToSelector:stateSelector] || ![video respondsToSelector:videoDataSelector]) return NO;
    id videoData = ((id (*)(id, SEL))objc_msgSend)(video, videoDataSelector);
    if (![videoData respondsToSelector:videoTypeSelector]) return NO;
    const long long videoType = ((long long (*)(id, SEL))objc_msgSend)(videoData, videoTypeSelector);
    const long long state = ((long long (*)(id, SEL))objc_msgSend)(receiver, stateSelector);
    YTKACEDebugLog(@"speed", @"hold eligible at 2x type=%lld state=%lld", videoType, state);
    return videoType == 0 && state == 3;
}

static void YTKACEInstallHoldSpeedHooks(void) {
    YTKACEInstallInstanceHook(
        @"YTMainAppVideoPlayerOverlayViewController", @"currentVideoIsEligibleToActivateSpeedmaster",
        (IMP)YTKACESpeedmasterEligible, &OriginalSpeedmasterEligible);
    const BOOL node = YTKACEInstallInstanceHook(
        @"ELMTextNode", @"setAttributedText:",
        (IMP)YTKACETextNodeSetAttributedText, &OriginalTextNodeSetAttributedText);
    const BOOL press = YTKACEInstallInstanceHook(
        @"YTSpeedmasterController", @"speedmasterDidLongPressWithRecognizer:",
        (IMP)YTKACESpeedmasterLongPress, &OriginalSpeedmasterLongPress);
    const BOOL activated = YTKACEInstallInstanceHook(
        @"YTSpeedmasterController", @"setIsSpeedmasterActivated:",
        (IMP)YTKACESpeedmasterActivated, &OriginalSpeedmasterActivated);
    (void)node;
    (void)activated;
    (void)press;
}

static IMP OriginalVarispeedInit;

static id YTKACEVarispeedInit(id receiver, SEL selector) {
    id controller = ((id (*)(id, SEL))OriginalVarispeedInit)(receiver, selector);
    if (controller == nil || !YTKACERateCeilingRaised()) return controller;
    Class optionClass = NSClassFromString(@"YTVarispeedSwitchControllerOption");
    SEL initializer = NSSelectorFromString(@"initWithTitle:rate:");
    if (optionClass == Nil || ![optionClass instancesRespondToSelector:initializer]) return controller;
    NSMutableDictionary<NSNumber *, NSString *> *titles = [NSMutableDictionary dictionary];
    id existing = [controller valueForKey:@"_options"];
    for (id option in [existing isKindOfClass:NSArray.class] ? existing : @[]) {
        if (![option respondsToSelector:@selector(rate)]) continue;
        const float rate = ((float (*)(id, SEL))objc_msgSend)(option, @selector(rate));
        id title = [option respondsToSelector:@selector(title)] ? [option valueForKey:@"title"] : nil;
        if ([title isKindOfClass:NSString.class]) titles[@(llroundf(rate * 100.0f))] = title;
    }
    static const float rates[] = {0.25f, 0.5f, 0.75f, 1.0f, 1.25f, 1.5f, 1.75f, 2.0f,
                                  2.5f, 3.0f, 3.5f, 4.0f, 4.5f, 5.0f};
    NSMutableArray *options = [NSMutableArray array];
    for (size_t index = 0; index < sizeof(rates) / sizeof(rates[0]); index++) {
        NSString *title = titles[@(llroundf(rates[index] * 100.0f))] ?: YTKACESpeedText(rates[index]);
        id option = ((id (*)(id, SEL, id, float))objc_msgSend)(
            [optionClass alloc], initializer, title, rates[index]);
        if (option != nil) [options addObject:option];
    }
    if (options.count != 0) [controller setValue:[options copy] forKey:@"_options"];
    return controller;
}

static id YTKACESpeedValue(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (![object respondsToSelector:selector]) return nil;
    // Only getters that return an object: a number read as one would crash.
    NSMethodSignature *signature = [object methodSignatureForSelector:selector];
    if (signature == nil || signature.methodReturnType[0] != '@') return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

// Shorts open YouTube's speed sheet from the server, capped at 2x. Videos
// build the same sheet from the local speed config, which goes to 5x. For
// Shorts, build it the same way and send it from the menu.
static __weak id YTKACESheetShortsPlayer;
static CFAbsoluteTime YTKACESheetShortsUntil;

static BOOL YTKACELocalSpeedSheetAvailable(void) {
    Class sheetClass = NSClassFromString(@"YTIPlaybackRateSelectorMenuSheetViewModel");
    return [sheetClass respondsToSelector:NSSelectorFromString(@"playbackRateSelectorMenuSheetViewModelWithConfig:")] &&
        [sheetClass respondsToSelector:NSSelectorFromString(@"defaultGranularVariableSpeedConfig")] &&
        [NSClassFromString(@"YTBAPlaybackRateSelectorMenuSheetFillerBlock")
            respondsToSelector:NSSelectorFromString(@"createInContainer:error:")] &&
        [NSClassFromString(@"YTCommandResponderEvent")
            respondsToSelector:NSSelectorFromString(@"eventWithCommand:fromView:displayTitle:firstResponder:")];
}

static double YTKACEPlayerMediaTime(id player) {
    SEL selector = NSSelectorFromString(@"currentVideoMediaTime");
    return [player respondsToSelector:selector] ? ((double (*)(id, SEL))objc_msgSend)(player, selector) : 0.0;
}

static NSArray *YTKACEAllPlayerControllers(UIView *view) {
    NSMutableArray *players = [NSMutableArray array];
    UIViewController *root = view.window.rootViewController;
    NSMutableArray *stack = root ? [NSMutableArray arrayWithObject:root] : [NSMutableArray array];
    Class playerClass = NSClassFromString(@"YTPlayerViewController");
    while (stack.count > 0 && stack.count < 500) {
        UIViewController *controller = stack.lastObject;
        [stack removeLastObject];
        if (playerClass != Nil && [controller isKindOfClass:playerClass]) [players addObject:controller];
        [stack addObjectsFromArray:controller.childViewControllers];
        if (controller.presentedViewController) [stack addObject:controller.presentedViewController];
    }
    return players;
}

// The sheet built here talks to a player block that isn't the Short's, so
// while it's open, point that block at the Short that's playing.
static IMP OriginalBlockGetRate;
static IMP OriginalBlockSetRate;
static IMP OriginalBlockGetRateModel;
static IMP OriginalBlockSetRateModel;

static id YTKACEBlockCall(IMP original, id receiver, SEL selector, id argument, NSError **error) {
    id shortsPlayer = YTKACESheetShortsPlayer;
    Ivar ivar = class_getInstanceVariable(object_getClass(receiver), "_playerViewController");
    id current = ivar ? object_getIvar(receiver, ivar) : nil;
    // Only when the block's own player is idle, so a real video player's
    // sheet is never redirected.
    const BOOL swap = ivar != NULL && shortsPlayer != nil && current != shortsPlayer &&
        CFAbsoluteTimeGetCurrent() <= YTKACESheetShortsUntil && YTKACEPlayerMediaTime(current) <= 0.0;
    if (swap) object_setIvar(receiver, ivar, shortsPlayer);
    id result = ((id (*)(id, SEL, id, NSError **))original)(receiver, selector, argument, error);
    if (swap) object_setIvar(receiver, ivar, current);
    return result;
}

static id YTKACEBlockGetRate(id receiver, SEL selector, id argument, NSError **error) {
    return YTKACEBlockCall(OriginalBlockGetRate, receiver, selector, argument, error);
}

static id YTKACEBlockSetRate(id receiver, SEL selector, id argument, NSError **error) {
    return YTKACEBlockCall(OriginalBlockSetRate, receiver, selector, argument, error);
}

static id YTKACEBlockGetRateModel(id receiver, SEL selector, id argument, NSError **error) {
    return YTKACEBlockCall(OriginalBlockGetRateModel, receiver, selector, argument, error);
}

static id YTKACEBlockSetRateModel(id receiver, SEL selector, id argument, NSError **error) {
    return YTKACEBlockCall(OriginalBlockSetRateModel, receiver, selector, argument, error);
}

static id YTKACESheetContainer(id menuResponder) {
    SEL contextSelector = NSSelectorFromString(@"context");
    if ([menuResponder respondsToSelector:contextSelector]) {
        id context = ((id (*)(id, SEL))objc_msgSend)(menuResponder, contextSelector);
        Ivar ivar = context ? class_getInstanceVariable(object_getClass(context), "_blockRegistryProvider") : NULL;
        id provider = ivar ? object_getIvar(context, ivar) : nil;
        SEL containerSelector = NSSelectorFromString(@"blocksContainer");
        if ([provider respondsToSelector:containerSelector]) {
            id container = ((id (*)(id, SEL))objc_msgSend)(provider, containerSelector);
            if (container != nil) return container;
        }
    }
    SEL registrySelector = NSSelectorFromString(@"blockRegistry");
    SEL getContainer = NSSelectorFromString(@"getContainer");
    for (id node = menuResponder; node != nil;
         node = [node isKindOfClass:UIResponder.class] ? [(UIResponder *)node nextResponder] : nil) {
        if (![node respondsToSelector:registrySelector]) continue;
        id registry = ((id (*)(id, SEL))objc_msgSend)(node, registrySelector);
        if ([registry respondsToSelector:getContainer]) {
            id container = ((id (*)(id, SEL))objc_msgSend)(registry, getContainer);
            if (container != nil) return container;
        }
    }
    return nil;
}

static BOOL YTKACEShowLocalSpeedSheet(id menuResponder, UIView *view) {
    if (menuResponder == nil || !YTKACELocalSpeedSheetAvailable()) return NO;
    Class sheetClass = NSClassFromString(@"YTIPlaybackRateSelectorMenuSheetViewModel");
    id config = ((id (*)(id, SEL))objc_msgSend)(sheetClass, NSSelectorFromString(@"defaultGranularVariableSpeedConfig"));
    id model = config ? ((id (*)(id, SEL, id))objc_msgSend)(
        sheetClass, NSSelectorFromString(@"playbackRateSelectorMenuSheetViewModelWithConfig:"), config) : nil;
    id container = YTKACESheetContainer(menuResponder);
    if (model == nil || container == nil) return NO;
    id command = nil;
    @try {
        NSError *error = nil;
        id filler = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(
            NSClassFromString(@"YTBAPlaybackRateSelectorMenuSheetFillerBlock"),
            NSSelectorFromString(@"createInContainer:error:"), container, &error);
        SEL buildCommand = NSSelectorFromString(@"getShowPlaybackRateSelectorMenuCommand:error:");
        if ([filler respondsToSelector:buildCommand]) {
            command = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(filler, buildCommand, model, &error);
        }
    } @catch (NSException *exception) {
        command = nil;
    }
    if (command == nil) return NO;

    // Remember the Short that's playing.
    id shortsPlayer = nil;
    NSArray *players = YTKACEAllPlayerControllers(view);
    for (id player in players) {
        if (!YTKACEPlayerIsShorts(player) || ![player isViewLoaded] || [player view].window == nil) continue;
        if (shortsPlayer == nil || YTKACEPlayerMediaTime(player) > YTKACEPlayerMediaTime(shortsPlayer)) {
            shortsPlayer = player;
        }
    }
    YTKACESheetShortsPlayer = shortsPlayer;
    YTKACESheetShortsUntil = CFAbsoluteTimeGetCurrent() + 60.0;
    id event = ((id (*)(id, SEL, id, id, id, id))objc_msgSend)(
        NSClassFromString(@"YTCommandResponderEvent"),
        NSSelectorFromString(@"eventWithCommand:fromView:displayTitle:firstResponder:"),
        command, view, nil, menuResponder);
    SEL send = NSSelectorFromString(@"send");
    if (![event respondsToSelector:send]) return NO;
    ((void (*)(id, SEL))objc_msgSend)(event, send);
    return YES;
}

// For the Shorts speed button: open the sheet from the Elements view the
// button sits in, which carries the Short's context.
BOOL YTKACEOpenShortsSpeedSheet(UIView *source) {
    SEL contextSelector = NSSelectorFromString(@"context");
    Class elementsClass = NSClassFromString(@"YTELMView");
    for (UIView *view = source; view != nil; view = view.superview) {
        if (elementsClass != Nil && [view isKindOfClass:elementsClass] && [view respondsToSelector:contextSelector]) {
            return YTKACEShowLocalSpeedSheet(view, source);
        }
    }
    return NO;
}

void YTKACERouteSpeedMenuItem(id renderers, id actions, UIView *view, id responder) {
    SEL open = NSSelectorFromString(@"didPressVarispeed:");
    SEL extensionSelector = NSSelectorFromString(@"messageForFieldNumber:");
    if (![renderers isKindOfClass:NSArray.class] || ![actions isKindOfClass:NSArray.class]) return;
    const BOOL canOpen = [responder respondsToSelector:open];
    if (!canOpen && !YTKACELocalSpeedSheetAvailable()) return;
    NSArray *items = renderers;
    NSArray *built = actions;
    for (NSUInteger index = 0; index < items.count && index < built.count; index++) {
        id options = YTKACESpeedValue(YTKACESpeedValue(items[index], @"elementRenderer"), @"compatibilityOptions");
        if (![options respondsToSelector:extensionSelector]) continue;
        id extension = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(options, extensionSelector, 396644439);
        id identifier = YTKACESpeedValue(extension, @"menuItemIdentifier");
        if (![identifier isKindOfClass:NSString.class] ||
            ![identifier isEqualToString:@"menu_item_playback_speed"]) {
            continue;
        }
        id action = built[index];
        SEL setHandler = NSSelectorFromString(@"setHandler:");
        if (![action respondsToSelector:setHandler]) return;
        __weak id weakResponder = responder;
        __weak UIView *weakView = view;
        dispatch_block_t handler = ^{
            id target = weakResponder;
            if (!canOpen) {
                YTKACEShowLocalSpeedSheet(target, weakView);
            } else if ([target respondsToSelector:open]) {
                ((void (*)(id, SEL, id))objc_msgSend)(target, open, weakView);
            }
        };
        ((void (*)(id, SEL, id))objc_msgSend)(action, setHandler, handler);
        @try {
            UIView *elementView = [YTKACESpeedValue(action, @"button") valueForKey:@"_elementView"];
            if ([elementView isKindOfClass:UIView.class]) elementView.userInteractionEnabled = NO;
        } @catch (__unused NSException *exception) {
        }
        return;
    }
}

void YTKACEInstallSpeedHooks(void) {
    YTKACEInstallInstanceHook(@"YTPlayerBlockImpl", @"getPlaybackRate:error:",
                              (IMP)YTKACEBlockGetRate, &OriginalBlockGetRate);
    YTKACEInstallInstanceHook(@"YTPlayerBlockImpl", @"setPlaybackRate:error:",
                              (IMP)YTKACEBlockSetRate, &OriginalBlockSetRate);
    YTKACEInstallInstanceHook(@"YTPlayerBlockImpl", @"getPlaybackRateModel:error:",
                              (IMP)YTKACEBlockGetRateModel, &OriginalBlockGetRateModel);
    YTKACEInstallInstanceHook(@"YTPlayerBlockImpl", @"setPlaybackRateModel:error:",
                              (IMP)YTKACEBlockSetRateModel, &OriginalBlockSetRateModel);
    YTKACEInstallInstanceHook(@"YTVarispeedSwitchControllerImpl", @"init",
                              (IMP)YTKACEVarispeedInit, &OriginalVarispeedInit);
    YTKACEInstallHoldSpeedHooks();
    if (YTKACERateCeilingRaised()) {
        YTKACEInstallMaximumRateHooks();
    }
    (void)YTKACESpeedCoordinator.sharedCoordinator;

    YTKACERegisterOverlayConfigurator(@"speed", ^(UIView *overlay, UIStackView *stack) {
        YTKACESpeedCoordinator *coordinator = YTKACESpeedCoordinator.sharedCoordinator;
        coordinator.overlay = overlay;

        UIButton *minus = YTKACEOverlayButton(
            stack,
            @"YTKACE Slower",
            @"minus.circle",
            coordinator,
            @selector(decrease)
        );
        UIButton *value = YTKACEOverlayButton(
            stack,
            @"YTKACE Speed",
            @"speedometer",
            coordinator,
            @selector(valueTapped:)
        );
        UIButton *plus = YTKACEOverlayButton(
            stack,
            @"YTKACE Faster",
            @"plus.circle",
            coordinator,
            @selector(increase)
        );
        [minus setImage:YTKACESpeedButtonImage(NO) forState:UIControlStateNormal];
        [plus setImage:YTKACESpeedButtonImage(YES) forState:UIControlStateNormal];
        coordinator.valueButton = value;
        YTKACESetSpeedTitle(value, YTKACESpeedText(coordinator.currentRate));
        BOOL hasHold = NO;
        for (UIGestureRecognizer *recognizer in value.gestureRecognizers) {
            if ([recognizer isKindOfClass:UILongPressGestureRecognizer.class]) hasHold = YES;
        }
        if (!hasHold) {
            UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc]
                initWithTarget:coordinator action:@selector(valueHeld:)];
            hold.minimumPressDuration = 0.4;
            [value addGestureRecognizer:hold];
        }
        [value setImage:nil forState:UIControlStateNormal];
        [value setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        value.titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold];
        for (NSLayoutConstraint *constraint in value.constraints) {
            if (constraint.firstAttribute == NSLayoutAttributeWidth) {
                constraint.active = NO;
            }
        }
        [value.widthAnchor constraintGreaterThanOrEqualToConstant:52.0].active = YES;
        value.titleLabel.adjustsFontSizeToFitWidth = NO;
        value.titleLabel.lineBreakMode = NSLineBreakByClipping;
        [value sizeToFit];

        BOOL hidden = !YTKACEFeatureEnabled(YTKACESpeedKey);
        BOOL sliderStyle = YTKACECCSliderStyle();
        minus.hidden = hidden || YTKACESpeedMenuStyle() || sliderStyle;
        value.hidden = hidden || sliderStyle;
        plus.hidden = hidden || YTKACESpeedMenuStyle() || sliderStyle;
    });
}
