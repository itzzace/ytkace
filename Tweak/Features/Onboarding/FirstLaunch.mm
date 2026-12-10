#import "../../YTKACE.h"
#import "../../UI/Notice.h"
#import "../../Runtime/Localization.h"
#import "../../Settings/YTKACERootOptionsController.h"
#import "../../UI/Assets.h"

#import <UIKit/UIKit.h>
#import <UIKit/UIGestureRecognizerSubclass.h>

static NSString * const YTKACEOnboardingKey = @"YTKACE.Preference.Onboarding.Shown";
// How long the app has to sit untouched before Quick Setup opens.
static const CFTimeInterval YTKACEFirstLaunchQuietSeconds = 3.0;

// Watches touches on a window without taking part in them.
@interface YTKACETouchWatcher : UIGestureRecognizer
@property(nonatomic, assign) CFTimeInterval lastTouch;
@property(nonatomic, assign) BOOL touching;
@end

@implementation YTKACETouchWatcher

- (instancetype)init {
    self = [super initWithTarget:nil action:NULL];
    if (self != nil) {
        self.cancelsTouchesInView = NO;
        self.delaysTouchesEnded = NO;
    }
    return self;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches;
    (void)event;
    self.touching = YES;
    self.lastTouch = CACurrentMediaTime();
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches;
    (void)event;
    self.lastTouch = CACurrentMediaTime();
}

- (void)finishWithEvent:(UIEvent *)event {
    self.lastTouch = CACurrentMediaTime();
    for (UITouch *touch in [event touchesForGestureRecognizer:self]) {
        if (touch.phase != UITouchPhaseEnded && touch.phase != UITouchPhaseCancelled) return;
    }
    self.touching = NO;
    self.state = UIGestureRecognizerStateFailed;
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches;
    [self finishWithEvent:event];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches;
    [self finishWithEvent:event];
}

- (void)reset {
    [super reset];
    self.touching = NO;
}

- (BOOL)canPreventGestureRecognizer:(UIGestureRecognizer *)recognizer {
    (void)recognizer;
    return NO;
}

- (BOOL)canBePreventedByGestureRecognizer:(UIGestureRecognizer *)recognizer {
    (void)recognizer;
    return NO;
}

@end

@interface YTKACEFirstLaunchFlow : NSObject
    <NSNetServiceBrowserDelegate, UIAdaptivePresentationControllerDelegate>
@property(nonatomic, strong) NSNetServiceBrowser *browser;
@property(nonatomic, weak) UIViewController *setup;
@property(nonatomic, strong) YTKACETouchWatcher *watcher;
@property(nonatomic, assign) NSInteger attempts;
@end

static YTKACEFirstLaunchFlow *YTKACEFirstLaunchInstance;

static UIWindow *YTKACEFirstLaunchWindow(void) {
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] ||
            scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isKeyWindow) {
                window = candidate;
                break;
            }
        }
    }
    return window;
}

static UIViewController *YTKACEFirstLaunchPresenter(void) {
    UIViewController *controller = YTKACEFirstLaunchWindow().rootViewController;
    while (controller.presentedViewController != nil) {
        controller = controller.presentedViewController;
    }
    return controller;
}

@implementation YTKACEFirstLaunchFlow

- (void)startCastRequest {
    self.browser = [NSNetServiceBrowser new];
    self.browser.delegate = self;
    [self.browser searchForServicesOfType:@"_googlecast._tcp." inDomain:@"local."];
    YTKACEStartCastDiscovery();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC),
        dispatch_get_main_queue(), ^{
            [self.browser stop];
            self.browser = nil;
        });
}

- (void)showSponsorBlockFrom:(UIViewController *)presenter {
    (void)presenter;
    if (YTKACEShowYouTubeDialog(
        YTKACELocalized(@"SponsorBlock"),
        YTKACELocalized(@"YTKACE uses SponsorBlock data.\nLicensed under CC BY-NC-SA 4.0."))) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC),
            dispatch_get_main_queue(), ^{ [self startCastRequest]; });
        return;
    }
    YTKACEShowNotice(YTKACELocalized(@"SponsorBlock data: CC BY-NC-SA 4.0"));
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC),
        dispatch_get_main_queue(), ^{ [self startCastRequest]; });
}

// Whether the user is in the middle of something. A new install usually
// starts with signing in: the tap lands first and YouTube's sign-in screen
// follows a moment later, so a recent touch counts as busy too.
- (BOOL)busyInWindow:(UIWindow *)window {
    if (self.watcher == nil) self.watcher = [YTKACETouchWatcher new];
    if (self.watcher.view != window) {
        [self.watcher.view removeGestureRecognizer:self.watcher];
        [window addGestureRecognizer:self.watcher];
        self.watcher.lastTouch = CACurrentMediaTime();
    }
    if (window.rootViewController.presentedViewController != nil) {
        // Whatever is showing has to close and the app settle again.
        self.watcher.lastTouch = CACurrentMediaTime();
        return YES;
    }
    return self.watcher.touching ||
        CACurrentMediaTime() - self.watcher.lastTouch < YTKACEFirstLaunchQuietSeconds;
}

- (void)showLater {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC),
        dispatch_get_main_queue(), ^{ [self show]; });
}

- (void)show {
    // A system prompt, such as the one sign-in raises, leaves the app inactive.
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        self.watcher.lastTouch = CACurrentMediaTime();
        [self showLater];
        return;
    }
    UIWindow *window = YTKACEFirstLaunchWindow();
    UIViewController *presenter = window.rootViewController;
    if (presenter == nil || presenter.view.window == nil) {
        self.attempts += 1;
        if (self.attempts < 20) [self showLater];
        return;
    }
    if ([self busyInWindow:window]) {
        [self showLater];
        return;
    }
    [self.watcher.view removeGestureRecognizer:self.watcher];
    self.watcher = nil;
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:YTKACEOnboardingKey];
    // Quick Setup comes first; the notices follow once it's closed.
    UINavigationController *setup = YTKACEMakeSetupNavigationController();
    if (setup == nil) {
        [self showNotices];
        return;
    }
    UIBarButtonItem *done = [[UIBarButtonItem alloc] initWithTitle:YTKACELocalized(@"Done")
                                                             style:UIBarButtonItemStyleDone
                                                            target:self
                                                            action:@selector(closeSetup)];
    // Same red as the switches.
    done.tintColor = YTKACEAccentColor();
    setup.viewControllers.firstObject.navigationItem.rightBarButtonItem = done;
    setup.presentationController.delegate = self;
    self.setup = setup;
    [presenter presentViewController:setup animated:YES completion:nil];
}

- (void)closeSetup {
    UIViewController *setup = self.setup;
    self.setup = nil;
    [setup dismissViewControllerAnimated:YES completion:^{ [self showNotices]; }];
}

// Swiping the sheet away skips closeSetup.
- (void)presentationControllerDidDismiss:(UIPresentationController *)controller {
    (void)controller;
    [self showNotices];
}

- (void)showNotices {
    if (YTKACEShowYouTubeDialog(
        @"YTKACE",
        YTKACELocalized(@"To change these, open the YTKACE tab and use the gear icon above."))) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC),
            dispatch_get_main_queue(), ^{
                UIViewController *nextPresenter = YTKACEFirstLaunchPresenter();
                if (nextPresenter != nil) [self showSponsorBlockFrom:nextPresenter];
            });
        return;
    }
    YTKACEShowNotice(YTKACELocalized(@"Settings live in the YTKACE tab, behind the gear icon."));
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC),
        dispatch_get_main_queue(), ^{
            UIViewController *nextPresenter = YTKACEFirstLaunchPresenter();
            if (nextPresenter != nil) [self showSponsorBlockFrom:nextPresenter];
        });
}

@end

void YTKACEScheduleFirstLaunch(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if ([NSUserDefaults.standardUserDefaults boolForKey:YTKACEOnboardingKey]) return;
        YTKACEFirstLaunchInstance = [YTKACEFirstLaunchFlow new];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC),
            dispatch_get_main_queue(), ^{ [YTKACEFirstLaunchInstance show]; });
    });
}
