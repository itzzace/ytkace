#import "RestartPrompt.h"
#import "YTKACESettingsPages.h"
#import "../Features/Downloads/DownloadCoordinator.h"
#import "../Runtime/Localization.h"
#import "../UI/Notice.h"

#import <stdlib.h>

static NSDictionary<NSString *, id> *YTKACELaunchSettings;
static BOOL YTKACERestartPending;

static BOOL YTKACESettingAppliesAtLaunch(NSString *key) {
    // The rest only change in the tab editor and Experiments.
    return YTKACEPreferenceNeedsRestart(key) ||
        [key hasPrefix:@"YTKACE.Preference.Tabs.Hidden."] ||
        [@[
            @"YTKACE.Preference.Tabs.Order",
            @"YTKACE.Preference.Tabs.CustomPlaylist",
            @"YTKACE.Preference.Experiments.Overrides",
            @"YTKACE.Experiments.Paused"
        ] containsObject:key];
}

static NSDictionary<NSString *, id> *YTKACECurrentLaunchSettings(void) {
    NSMutableDictionary<NSString *, id> *settings = [NSMutableDictionary dictionary];
    [NSUserDefaults.standardUserDefaults.dictionaryRepresentation
        enumerateKeysAndObjectsUsingBlock:^(NSString *key, id value, __unused BOOL *stop) {
        // Off and never set mean the same, so turning a switch on and off again isn't a change.
        if (YTKACESettingAppliesAtLaunch(key) && ![value isEqual:@0]) settings[key] = value;
    }];
    return settings;
}

void YTKACERecordLaunchSettings(void) {
    YTKACELaunchSettings = YTKACECurrentLaunchSettings();
}

static void YTKACEAskToRestart(void) {
    if (!YTKACERestartPending) return;
    YTKACERestartPending = NO;
    if ([YTKACECurrentLaunchSettings() isEqualToDictionary:YTKACELaunchSettings]) return;
    NSString *message = YTKACELocalized(@"Some changes won't apply until YouTube restarts.");
    if (YTKACEDownloadCoordinator.sharedCoordinator.activeJobCount > 0) {
        message = [NSString stringWithFormat:@"%@\n\n%@", message,
                   YTKACELocalized(@"Downloads in progress will stop.")];
    }
    YTKACEShowYouTubeChoice(YTKACELocalized(@"Restart Needed"), message,
                            YTKACELocalized(@"Close YouTube"), YTKACELocalized(@"Later"), ^{
        [NSUserDefaults.standardUserDefaults synchronize];
        exit(0);
    });
}

// An empty child of a settings page. UIKit tells it when the page goes away,
// however that happens (back, swipe, X or a sheet dragged down), including for
// YouTube's own settings screen, without hooking it.
@interface YTKACESettingsExitObserver : UIViewController
@property(nonatomic, weak) UIViewController *root;
@property(nonatomic, weak) UINavigationController *navigation;
@end

@implementation YTKACESettingsExitObserver

- (BOOL)settingsAreOpen {
    if (self.root == nil || ![self.navigation.viewControllers containsObject:self.root]) return NO;
    // Something full screen can cover settings without closing them.
    return self.navigation.view.window != nil || self.navigation.presentedViewController != nil;
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    // Let the transition finish, so the stack and window are up to date.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (![self settingsAreOpen]) YTKACEAskToRestart();
    });
}

@end

static void YTKACEObserveExit(UIViewController *page, UIViewController *root,
                              UINavigationController *navigation) {
    for (UIViewController *child in page.childViewControllers) {
        if ([child isKindOfClass:YTKACESettingsExitObserver.class]) return;
    }
    YTKACESettingsExitObserver *observer = [YTKACESettingsExitObserver new];
    observer.root = root;
    observer.navigation = navigation;
    [page addChildViewController:observer];
    observer.view.frame = CGRectZero;
    observer.view.hidden = YES;
    [page.view addSubview:observer.view];
    [observer didMoveToParentViewController:page];
}

void YTKACEAskToRestartAfterLeaving(UIViewController *controller) {
    YTKACERestartPending = YES;
    UINavigationController *navigation = controller.navigationController;
    NSArray<UIViewController *> *stack = navigation.viewControllers;
    if (stack.count == 0) return;
    // Settings start at the first YTKACE page, or at the YouTube screen under
    // it that lists them. Search results sit right on that screen.
    NSUInteger first = [stack indexOfObjectPassingTest:^BOOL(UIViewController *page, __unused NSUInteger index,
                                                            __unused BOOL *stop) {
        return [NSStringFromClass(page.class) hasPrefix:@"YTKACE"];
    }];
    if (first == NSNotFound) first = stack.count - 1;
    else if (first > 0) first--;
    for (NSUInteger index = first; index < stack.count; index++) {
        YTKACEObserveExit(stack[index], stack[first], navigation);
    }
}
