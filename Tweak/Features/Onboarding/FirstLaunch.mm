#import "../../YTKACE.h"
#import "../../Runtime/Localization.h"
#import "../../Settings/YTKACERootOptionsController.h"
#import "../../Settings/YTKACESettingsPages.h"
#import "../../UI/Assets.h"
#import "../Downloads/DownloadLog.h"

#import <UIKit/UIKit.h>
#import <UIKit/UIGestureRecognizerSubclass.h>

static NSString * const YTKACEOnboardingKey = @"YTKACE.Preference.Onboarding.Shown";
// How long the home screen has to be up before the welcome opens.
static const CFTimeInterval YTKACEFirstLaunchHomeSeconds = 1.5;
// How long after the last touch, since a tap can open sign-in a moment later.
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

// Black with two slow red glows; sits behind the whole first-launch sheet.
@interface YTKACEGlowView : UIView
@property(nonatomic, strong) NSArray<CAGradientLayer *> *glows;
@end

@implementation YTKACEGlowView

static CAGradientLayer *YTKACEGlowLayer(UIColor *color) {
    CAGradientLayer *glow = [CAGradientLayer layer];
    glow.type = kCAGradientLayerRadial;
    glow.colors = @[(id)color.CGColor, (id)[color colorWithAlphaComponent:0].CGColor];
    glow.startPoint = CGPointMake(0.5, 0.5);
    glow.endPoint = CGPointMake(1, 1);
    return glow;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self != nil) {
        self.backgroundColor = UIColor.blackColor;
        self.userInteractionEnabled = NO;
        self.glows = @[
            YTKACEGlowLayer([YTKACEAccentColor() colorWithAlphaComponent:0.55]),
            YTKACEGlowLayer([UIColor colorWithRed:0.45 green:0 blue:0.12 alpha:0.5]),
        ];
        for (CAGradientLayer *glow in self.glows) [self.layer addSublayer:glow];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGSize size = self.bounds.size;
    CGFloat side = MAX(size.width, size.height) * 0.9;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.glows[0].bounds = CGRectMake(0, 0, side, side);
    self.glows[0].position = CGPointMake(size.width * 0.2, size.height * 0.08);
    self.glows[1].bounds = CGRectMake(0, 0, side, side);
    self.glows[1].position = CGPointMake(size.width * 0.9, size.height * 0.95);
    [CATransaction commit];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window == nil) return;
    // Slow drift so the glow feels alive without drawing the eye.
    NSArray<NSValue *> *drift = @[[NSValue valueWithCGPoint:CGPointMake(0.18, 0.06)],
                                  [NSValue valueWithCGPoint:CGPointMake(-0.15, -0.07)]];
    [self.glows enumerateObjectsUsingBlock:^(CAGradientLayer *glow, NSUInteger index, BOOL *stop) {
        (void)stop;
        if ([glow animationForKey:@"drift"] != nil) return;
        CGPoint offset = drift[index].CGPointValue;
        CGSize size = self.bounds.size;
        CABasicAnimation *move = [CABasicAnimation animationWithKeyPath:@"transform"];
        CATransform3D end = CATransform3DMakeTranslation(offset.x * size.width, offset.y * size.height, 0);
        move.toValue = [NSValue valueWithCATransform3D:CATransform3DScale(end, 1.12, 1.12, 1)];
        move.duration = index == 0 ? 9 : 12;
        move.autoreverses = YES;
        move.repeatCount = HUGE_VALF;
        move.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [glow addAnimation:move forKey:@"drift"];
    }];
}

@end

// The first screen of a new install: what YTKACE does, then Continue opens Quick Setup.
@interface YTKACEWelcomeController : UIViewController
@property(nonatomic, copy) void (^onContinue)(BOOL setup);
@property(nonatomic, strong) NSArray<UIView *> *entrance;
@end

@implementation YTKACEWelcomeController

- (instancetype)init {
    self = [super initWithNibName:nil bundle:nil];
    if (self != nil) {
        self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    }
    return self;
}

- (UIView *)rowWithImage:(UIImage *)image title:(NSString *)title detail:(NSString *)detail {
    UIView *row = [UIView new];
    row.backgroundColor = [UIColor colorWithWhite:1 alpha:0.07];
    row.layer.cornerRadius = 14;
    row.layer.cornerCurve = kCACornerCurveContinuous;

    if (image.isSymbolImage) {
        image = [image imageWithConfiguration:[UIImageSymbolConfiguration
            configurationWithPointSize:20 weight:UIImageSymbolWeightMedium]];
    }
    UIImageView *icon = [[UIImageView alloc] initWithImage:
        [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
    icon.tintColor = UIColor.whiteColor;
    icon.contentMode = UIViewContentModeScaleAspectFit;
    UIView *badge = [UIView new];
    badge.backgroundColor = YTKACEAccentColor();
    badge.layer.cornerRadius = 10;
    badge.layer.cornerCurve = kCACornerCurveContinuous;
    [badge addSubview:icon];

    UILabel *titleLabel = [UILabel new];
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    titleLabel.textColor = UIColor.whiteColor;
    UILabel *detailLabel = [UILabel new];
    detailLabel.text = detail;
    detailLabel.font = [UIFont systemFontOfSize:13.5];
    detailLabel.textColor = [UIColor colorWithWhite:1 alpha:0.6];
    detailLabel.numberOfLines = 0;
    UIStackView *text = [[UIStackView alloc] initWithArrangedSubviews:@[titleLabel, detailLabel]];
    text.axis = UILayoutConstraintAxisVertical;
    text.spacing = 2;

    for (UIView *view in @[icon, badge, text]) view.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:badge];
    [row addSubview:text];
    [NSLayoutConstraint activateConstraints:@[
        [badge.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:14],
        [badge.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [badge.widthAnchor constraintEqualToConstant:40],
        [badge.heightAnchor constraintEqualToConstant:40],
        [icon.centerXAnchor constraintEqualToAnchor:badge.centerXAnchor],
        [icon.centerYAnchor constraintEqualToAnchor:badge.centerYAnchor],
        [icon.widthAnchor constraintEqualToConstant:24],
        [icon.heightAnchor constraintEqualToConstant:24],
        [text.leadingAnchor constraintEqualToAnchor:badge.trailingAnchor constant:14],
        [text.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-14],
        [text.topAnchor constraintEqualToAnchor:row.topAnchor constant:13],
        [text.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-13],
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:66],
    ]];
    return row;
}

- (UIButton *)linkWithImage:(NSString *)image title:(NSString *)title action:(SEL)action {
    UIButton *link = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImage *logo = [YTKACEAssetImage(image, nil) imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    [link setImage:logo forState:UIControlStateNormal];
    [link setTitle:[@"  " stringByAppendingString:title] forState:UIControlStateNormal];
    link.tintColor = [UIColor colorWithWhite:1 alpha:0.55];
    link.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    [link addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return link;
}

- (void)openURL:(NSString *)primary fallback:(NSString *)fallback {
    UIApplication *app = UIApplication.sharedApplication;
    [app openURL:[NSURL URLWithString:primary] options:@{} completionHandler:^(BOOL opened) {
        if (!opened && fallback != nil) {
            [app openURL:[NSURL URLWithString:fallback] options:@{} completionHandler:nil];
        }
    }];
}

- (void)openGitHub {
    [self openURL:@"https://github.com/itzzace/ytkace" fallback:nil];
}

- (void)openTelegram {
    [self openURL:@"tg://resolve?domain=ytkace" fallback:@"https://t.me/ytkace"];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    UIView *view = self.view;
    view.backgroundColor = UIColor.clearColor;

    UIColor *red = YTKACEAccentColor();

    UILabel *title = [UILabel new];
    title.text = @"YTKACE";
    title.font = [UIFont systemFontOfSize:44 weight:UIFontWeightHeavy];
    title.textColor = UIColor.whiteColor;
    title.textAlignment = NSTextAlignmentCenter;
    title.layer.shadowColor = red.CGColor;
    title.layer.shadowRadius = 18;
    title.layer.shadowOpacity = 0.9;
    title.layer.shadowOffset = CGSizeZero;

    UILabel *subtitle = [UILabel new];
    subtitle.text = YTKACELocalized(@"YouTube, your way.");
    subtitle.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    subtitle.textColor = [UIColor colorWithWhite:1 alpha:0.65];
    subtitle.textAlignment = NSTextAlignmentCenter;

    NSArray<UIView *> *rows = @[
        [self rowWithImage:YTKACEDownloadTabImage(NO) title:YTKACELocalized(@"Downloads")
                     detail:YTKACELocalized(@"Videos, audio, Shorts and playlists.")],
        [self rowWithImage:YTKACEAssetImage(@"sponsorblock_shield_template", @"forward.end") title:YTKACELocalized(@"SponsorBlock")
                     detail:YTKACELocalized(@"Skip sponsors and other segments.")],
        [self rowWithImage:[UIImage systemImageNamed:@"play.rectangle"] title:YTKACELocalized(@"Playback")
                     detail:YTKACELocalized(@"Background play, PiP, speed and gestures.")],
        [self rowWithImage:YTKACEYouTubeIconImage(333) ?: YTKACEYouTubeImage(@[@"yt_outline_list_queue_24pt"], @"list.bullet") title:YTKACELocalized(@"Queue")
                     detail:YTKACELocalized(@"Play next and play last without Premium.")],
        [self rowWithImage:[UIImage systemImageNamed:@"drop"] title:YTKACELocalized(@"Interface")
                     detail:YTKACELocalized(@"OLED mode, tabs and Liquid Glass.")],
    ];

    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[title, subtitle]];
    header.axis = UILayoutConstraintAxisVertical;
    header.spacing = 6;
    UIStackView *list = [[UIStackView alloc] initWithArrangedSubviews:rows];
    list.axis = UILayoutConstraintAxisVertical;
    list.spacing = 10;
    // Replaces the two notices that used to follow first launch.
    UILabel *notes = [UILabel new];
    notes.text = [NSString stringWithFormat:@"%@\n%@",
        YTKACELocalized(@"Find settings behind the gear in the YTKACE tab, or in YouTube Settings."),
        YTKACELocalized(@"SponsorBlock data: CC BY-NC-SA 4.0")];
    notes.font = [UIFont systemFontOfSize:12.5];
    notes.textColor = [UIColor colorWithWhite:1 alpha:0.45];
    notes.textAlignment = NSTextAlignmentCenter;
    notes.numberOfLines = 0;

    UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:@[header, list, notes]];
    content.axis = UILayoutConstraintAxisVertical;
    content.spacing = 32;

    UIScrollView *scroll = [UIScrollView new];
    scroll.alwaysBounceVertical = NO;
    scroll.showsVerticalScrollIndicator = NO;
    [scroll addSubview:content];

    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:YTKACELocalized(@"Quick Setup") forState:UIControlStateNormal];
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    button.backgroundColor = red;
    button.layer.cornerRadius = 26;
    button.layer.cornerCurve = kCACornerCurveContinuous;
    [button addTarget:self action:@selector(continueTapped) forControlEvents:UIControlEventTouchUpInside];

    UIButton *skip = [UIButton buttonWithType:UIButtonTypeSystem];
    [skip setTitle:YTKACELocalized(@"Skip") forState:UIControlStateNormal];
    [skip setTitleColor:[UIColor colorWithWhite:1 alpha:0.6] forState:UIControlStateNormal];
    skip.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    [skip addTarget:self action:@selector(skipTapped) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *links = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self linkWithImage:@"welcome_github" title:@"GitHub" action:@selector(openGitHub)],
        [self linkWithImage:@"welcome_telegram" title:@"Telegram" action:@selector(openTelegram)],
    ]];
    links.spacing = 28;

    for (UIView *item in @[scroll, content, button, skip, links]) item.translatesAutoresizingMaskIntoConstraints = NO;
    [view addSubview:scroll];
    [view addSubview:button];
    [view addSubview:skip];
    [view addSubview:links];
    UILayoutGuide *safe = view.safeAreaLayoutGuide;
    UILayoutGuide *readable = view.readableContentGuide;
    NSLayoutConstraint *center = [content.centerYAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.centerYAnchor];
    center.priority = UILayoutPriorityDefaultLow;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:skip.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:button.topAnchor constant:-12],
        [content.topAnchor constraintGreaterThanOrEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:24],
        [content.bottomAnchor constraintLessThanOrEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-12],
        [scroll.contentLayoutGuide.heightAnchor constraintGreaterThanOrEqualToAnchor:scroll.frameLayoutGuide.heightAnchor],
        center,
        [content.leadingAnchor constraintEqualToAnchor:readable.leadingAnchor constant:4],
        [content.trailingAnchor constraintEqualToAnchor:readable.trailingAnchor constant:-4],
        [content.widthAnchor constraintLessThanOrEqualToConstant:460],
        [button.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [button.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [button.heightAnchor constraintEqualToConstant:52],
        [button.bottomAnchor constraintEqualToAnchor:links.topAnchor constant:-8],
        [links.centerXAnchor constraintEqualToAnchor:view.centerXAnchor],
        [links.heightAnchor constraintEqualToConstant:40],
        [links.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-4],
        [skip.topAnchor constraintEqualToAnchor:safe.topAnchor constant:4],
        [skip.trailingAnchor constraintEqualToAnchor:readable.trailingAnchor],
        [skip.heightAnchor constraintEqualToConstant:40],
    ]];
    self.entrance = [@[header] arrayByAddingObjectsFromArray:[rows arrayByAddingObjectsFromArray:@[notes, button, links, skip]]];
    for (UIView *item in self.entrance) {
        item.alpha = 0;
        item.transform = CGAffineTransformMakeTranslation(0, 24);
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.navigationController setNavigationBarHidden:YES animated:animated];
    UISheetPresentationController *sheet = self.navigationController.sheetPresentationController;
    if (sheet != nil && sheet.detents.count > 1) {
        [sheet animateChanges:^{
            sheet.detents = @[UISheetPresentationControllerDetent.largeDetent];
        }];
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.navigationController setNavigationBarHidden:NO animated:animated];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (self.entrance == nil) return;
    [self.entrance enumerateObjectsUsingBlock:^(UIView *item, NSUInteger index, BOOL *stop) {
        (void)stop;
        [UIView animateWithDuration:0.7 delay:0.08 * index usingSpringWithDamping:0.85
              initialSpringVelocity:0 options:0 animations:^{
            item.alpha = 1;
            item.transform = CGAffineTransformIdentity;
        } completion:nil];
    }];
    self.entrance = nil;
}

- (void)finishOpeningSetup:(BOOL)setup {
    if (self.onContinue != nil) self.onContinue(setup);
}

- (void)continueTapped {
    [self finishOpeningSetup:YES];
}

- (void)skipTapped {
    [self finishOpeningSetup:NO];
}

@end

@interface YTKACEFirstLaunchFlow : NSObject
    <NSNetServiceBrowserDelegate, UIAdaptivePresentationControllerDelegate>
@property(nonatomic, strong) NSNetServiceBrowser *browser;
@property(nonatomic, strong) UIViewController *setup;
@property(nonatomic, strong) YTKACETouchWatcher *watcher;
@property(nonatomic, assign) NSInteger attempts;
@property(nonatomic, assign) CFTimeInterval homeShown;
@end

static YTKACEFirstLaunchFlow *YTKACEFirstLaunchInstance;

// The tab bar is on screen once YouTube is past its logo and on the home screen.
static BOOL YTKACEHomeScreenShowing(UIView *view) {
    static Class pivotBar;
    if (pivotBar == Nil) pivotBar = NSClassFromString(@"YTPivotBarView");
    if (pivotBar != Nil && [view isKindOfClass:pivotBar]) return !view.hidden && view.alpha > 0.01;
    for (UIView *subview in view.subviews) {
        if (YTKACEHomeScreenShowing(subview)) return YES;
    }
    return NO;
}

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

// Whether the user is in the middle of something. A new install usually
// starts with signing in: the tap lands first and YouTube's sign-in screen
// follows a moment later, so a recent touch counts as busy too.
- (BOOL)busyInWindow:(UIWindow *)window {
    if (self.watcher == nil) self.watcher = [YTKACETouchWatcher new];
    if (self.watcher.view != window) {
        [self.watcher.view removeGestureRecognizer:self.watcher];
        [window addGestureRecognizer:self.watcher];
    }
    // Wait for the home screen, then give it a moment to settle.
    if (!YTKACEHomeScreenShowing(window)) {
        self.homeShown = 0;
        return YES;
    }
    if (self.homeShown == 0) self.homeShown = CACurrentMediaTime();
    if (CACurrentMediaTime() - self.homeShown < YTKACEFirstLaunchHomeSeconds) return YES;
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
    // One sheet: welcome first (it carries the settings and SponsorBlock notes),
    // then Quick Setup pushed inside it.
    YTKACEWelcomeController *welcome = [YTKACEWelcomeController new];
    __weak YTKACEFirstLaunchFlow *weakSelf = self;
    welcome.onContinue = ^(BOOL wantsSetup) {
        YTKACEDebugLog(@"onboarding", @"welcome closed setup=%d", wantsSetup);
        if (wantsSetup) [weakSelf pushSetup];
        else [weakSelf closeSetup];
    };
    UINavigationController *sheet = [[UINavigationController alloc] initWithRootViewController:welcome];
    sheet.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    YTKACEGlowView *glowView = [[YTKACEGlowView alloc] initWithFrame:sheet.view.bounds];
    glowView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [sheet.view insertSubview:glowView atIndex:0];
    // A card on iPhone, a centered card on iPad.
    sheet.modalPresentationStyle = UIModalPresentationFormSheet;
    sheet.preferredContentSize = CGSizeMake(500, 780);
    sheet.sheetPresentationController.prefersGrabberVisible = YES;
    // Swiping down counts as Skip.
    sheet.presentationController.delegate = self;
    self.setup = sheet;
    YTKACEDebugLog(@"onboarding", @"welcome shown %.1fs after home", CACurrentMediaTime() - self.homeShown);
    [presenter presentViewController:sheet animated:YES completion:nil];
}

- (void)pushSetup {
    UINavigationController *sheet = (UINavigationController *)self.setup;
    UIViewController *setup = YTKACEMakeSettingsPage(@"setup");
    if (setup == nil || sheet == nil) {
        [self closeSetup];
        return;
    }
    UIBarButtonItem *done = [[UIBarButtonItem alloc] initWithTitle:YTKACELocalized(@"Done")
                                                             style:UIBarButtonItemStyleDone
                                                            target:self
                                                            action:@selector(closeSetup)];
    // Same red as the switches.
    done.tintColor = YTKACEAccentColor();
    setup.navigationItem.rightBarButtonItem = done;
    YTKACESetSettingsPageClear(setup);
    // Lay the rows out first, so the card shrinks straight to the right height.
    setup.view.frame = sheet.view.bounds;
    [setup.view setNeedsLayout];
    [setup.view layoutIfNeeded];
    if ([setup isKindOfClass:UITableViewController.class]) {
        UITableView *table = ((UITableViewController *)setup).tableView;
        [table reloadData];
        [table layoutIfNeeded];
    }
    [sheet pushViewController:setup animated:YES];
    [self fitSheetToSetup:setup];
}

// The welcome needs the full card; Quick Setup only needs its rows.
- (void)fitSheetToSetup:(UIViewController *)setup {
    UISheetPresentationController *controller = self.setup.sheetPresentationController;
    if (controller == nil) return;
    if (@available(iOS 16.0, *)) {
        __weak UIViewController *weakSetup = setup;
        __weak UIViewController *weakSheet = self.setup;
        UISheetPresentationControllerDetent *fit = [UISheetPresentationControllerDetent
            customDetentWithIdentifier:@"ytkace.setup"
            resolver:^CGFloat(id<UISheetPresentationControllerDetentResolutionContext> context) {
                UITableView *table = [weakSetup isKindOfClass:UITableViewController.class] ?
                    ((UITableViewController *)weakSetup).tableView : nil;
                [table layoutIfNeeded];
                // The bar can still be hidden from the welcome page here, so use its usual height.
                CGFloat bar = MAX(CGRectGetHeight(((UINavigationController *)weakSheet).navigationBar.frame), 56.0);
                CGFloat bottom = weakSheet.view.window.safeAreaInsets.bottom;
                CGFloat height = table.contentSize.height + bar + bottom + 16.0;
                return table == nil || height < 200.0 ? context.maximumDetentValue :
                    MIN(height, context.maximumDetentValue);
            }];
        [controller animateChanges:^{
            controller.detents = @[fit, UISheetPresentationControllerDetent.largeDetent];
            controller.selectedDetentIdentifier = @"ytkace.setup";
        }];

    }
}

- (void)closeSetup {
    UIViewController *setup = self.setup;
    self.setup = nil;
    [setup dismissViewControllerAnimated:YES completion:^{ [self finish]; }];
}

// Swiping the sheet away skips closeSetup.
- (void)presentationControllerDidDismiss:(UIPresentationController *)controller {
    (void)controller;
    self.setup = nil;
    [self finish];
}

// The local network prompt that Cast needs, asked once onboarding is out of the way.
- (void)finish {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 600 * NSEC_PER_MSEC),
        dispatch_get_main_queue(), ^{ [self startCastRequest]; });
}

@end

void YTKACEScheduleFirstLaunch(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if ([NSUserDefaults.standardUserDefaults boolForKey:YTKACEOnboardingKey]) return;
        YTKACEFirstLaunchInstance = [YTKACEFirstLaunchFlow new];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC),
            dispatch_get_main_queue(), ^{ [YTKACEFirstLaunchInstance show]; });
    });
}
