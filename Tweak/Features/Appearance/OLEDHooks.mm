#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Interface/NavigationVisibility.h"

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static NSMutableDictionary<NSString *, NSValue *> *YTKACEOLEDOriginals;
static IMP OriginalActionSheetDidAppear;
static IMP OriginalActionSheetWillAppear;
static IMP OriginalActionSheetDidLayout;
static IMP OriginalAppTraitChanged;
static IMP OriginalAppStatusBarStyle;

static NSValue *YTKACEOLEDValue(IMP implementation) {
    return [NSValue value:&implementation withObjCType:@encode(IMP)];
}

static IMP YTKACEOLEDImplementation(NSValue *value) {
    IMP implementation = NULL;
    [value getValue:&implementation];
    return implementation;
}

static NSString *YTKACEOLEDOriginalKey(id receiver, SEL selector) {
    BOOL classMethod = object_isClass(receiver);
    Class cls = classMethod ? receiver : [receiver class];
    return [NSString stringWithFormat:@"%@|%@|%@",
            classMethod ? @"+" : @"-",
            NSStringFromClass(cls),
            NSStringFromSelector(selector)];
}

static UIColor *YTKACEOLEDColor(id receiver, SEL selector) {
    IMP original = YTKACEOLEDImplementation(
        YTKACEOLEDOriginals[YTKACEOLEDOriginalKey(receiver, selector)]
    );
    UIColor *base = original == NULL
        ? nil
        : ((id (*)(id, SEL))original)(receiver, selector);
    if (!YTKACEFeatureEnabled(YTKACEOLEDKey)) return base;
    // light mode: leave YouTube's colors alone
    if (!YTKACEOLEDActive(nil)) return base;
    __weak id weakReceiver = receiver;
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        if (YTKACEOLEDActive(traits)) return UIColor.blackColor;
        id target = weakReceiver;
        UIColor *current = target == nil || original == NULL
            ? base
            : ((id (*)(id, SEL))original)(target, selector);
        return current == nil ? [UIColor.systemBackgroundColor
            resolvedColorWithTraitCollection:traits]
            : [current resolvedColorWithTraitCollection:traits];
    }];
}

static void YTKACERefreshStatusBars(UIViewController *controller) {
    if (controller == nil) return;
    [controller setNeedsStatusBarAppearanceUpdate];
    if ([controller isKindOfClass:UINavigationController.class]) {
        YTKACERefreshStatusBars(((UINavigationController *)controller).visibleViewController);
    } else if ([controller isKindOfClass:UITabBarController.class]) {
        YTKACERefreshStatusBars(((UITabBarController *)controller).selectedViewController);
    }
    YTKACERefreshStatusBars(controller.presentedViewController);
}

static NSInteger YTKACEAppStatusBarStyle(UIViewController *receiver,
                                         SEL selector) {
    NSInteger original = OriginalAppStatusBarStyle == NULL
        ? UIStatusBarStyleDefault
        : ((NSInteger (*)(id, SEL))OriginalAppStatusBarStyle)(receiver, selector);
    if (!YTKACEFeatureEnabled(YTKACEOLEDKey)) return original;
    UIUserInterfaceStyle style = receiver.traitCollection.userInterfaceStyle;
    NSInteger result = style == UIUserInterfaceStyleDark
        ? UIStatusBarStyleLightContent
        : UIStatusBarStyleDarkContent;
    return result;
}

static void YTKACEAppTraitChanged(UIViewController *receiver,
                                  SEL selector,
                                  UITraitCollection *previous) {
    if (OriginalAppTraitChanged != NULL) {
        ((void (*)(id, SEL, id))OriginalAppTraitChanged)(receiver, selector, previous);
    }
    if (previous != nil &&
        ![receiver.traitCollection
            hasDifferentColorAppearanceComparedToTraitCollection:previous]) return;
    if (!YTKACEFeatureEnabled(YTKACEOLEDKey)) return;
    [receiver setNeedsStatusBarAppearanceUpdate];
    [receiver.view setNeedsLayout];
    YTKACERefreshNavigationAppearance();
    dispatch_async(dispatch_get_main_queue(), ^{
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class] ||
                scene.activationState != UISceneActivationStateForegroundActive) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                YTKACERefreshStatusBars(window.rootViewController);
                [window setNeedsLayout];
            }
        }
        YTKACERefreshNavigationAppearance();
    });
}

static void YTKACEInstallColorHook(NSString *className,
                                   NSString *selectorName,
                                   BOOL classMethod) {
    IMP original = NULL;
    BOOL installed = classMethod
        ? YTKACEInstallClassHook(className,
                                selectorName,
                                (IMP)YTKACEOLEDColor,
                                &original)
        : YTKACEInstallInstanceHook(className,
                                   selectorName,
                                   (IMP)YTKACEOLEDColor,
                                   &original);
    if (!installed || original == NULL) return;
    NSString *key = [NSString stringWithFormat:@"%@|%@|%@",
                     classMethod ? @"+" : @"-",
                     className,
                     selectorName];
    if (YTKACEOLEDOriginals[key] == nil) {
        YTKACEOLEDOriginals[key] = YTKACEOLEDValue(original);
    }
}

static void YTKACECollectQualityLabels(UIView *view,
                                       NSMutableArray<UILabel *> *labels) {
    if ([view isKindOfClass:UILabel.class]) {
        UILabel *label = (UILabel *)view;
        NSString *text = label.text ?: @"";
        NSRegularExpression *pattern = [NSRegularExpression
            regularExpressionWithPattern:@"^\\s*\\d{3,4}p(?:60)?" options:0 error:nil];
        if ([text localizedCaseInsensitiveContainsString:@"quality"] ||
            [pattern firstMatchInString:text options:0
                range:NSMakeRange(0, text.length)] != nil) {
            [labels addObject:label];
        }
    }
    for (UIView *child in view.subviews) {
        YTKACECollectQualityLabels(child, labels);
    }
}

static UIView *YTKACECommonAncestor(NSArray<UIView *> *views, UIView *limit) {
    UIView *candidate = views.firstObject;
    while (candidate != nil && candidate != limit.superview) {
        BOOL containsAll = YES;
        for (UIView *view in views) {
            if (view != candidate && ![view isDescendantOfView:candidate]) {
                containsAll = NO;
                break;
            }
        }
        if (containsAll) return candidate;
        candidate = candidate.superview;
    }
    return nil;
}

static void YTKACEBlackenQualitySurface(UIView *view) {
    if ([view isKindOfClass:UIVisualEffectView.class]) {
        UIVisualEffectView *effect = (UIVisualEffectView *)view;
        effect.effect = nil;
        effect.contentView.backgroundColor = UIColor.blackColor;
    }
    UIColor *background = view.backgroundColor;
    CGFloat alpha = background == nil ? 0.0 : CGColorGetAlpha(background.CGColor);
    if (alpha > 0.01 || [view isKindOfClass:UITableView.class] ||
        [view isKindOfClass:UICollectionView.class]) {
        view.backgroundColor = UIColor.blackColor;
    }
    if ([view isKindOfClass:UILabel.class]) {
        ((UILabel *)view).textColor = UIColor.whiteColor;
    }
    for (UIView *child in view.subviews) {
        YTKACEBlackenQualitySurface(child);
    }
}

// The sheet's own dark gray surface: opaque, neutral and dark. Filled buttons (white in dark
// mode), highlighted rows and thumbnails aren't, so they keep their colors.
static BOOL YTKACEIsDarkGraySurface(UIColor *color, UITraitCollection *traits) {
    if (color == nil) return NO;
    color = [color resolvedColorWithTraitCollection:traits];
    CGFloat red = 0.0, green = 0.0, blue = 0.0, alpha = 0.0, white = 0.0;
    if ([color getRed:&red green:&green blue:&blue alpha:&alpha]) {
        if (fabs(red - green) > 0.04 || fabs(green - blue) > 0.04) return NO;
        white = (red + green + blue) / 3.0;
    } else if (![color getWhite:&white alpha:&alpha]) {
        return NO;
    }
    return alpha > 0.9 && white > 0.01 && white < 0.25;
}

static void YTKACEBlackenELMSurface(UIView *view,
                                    CGFloat minimumWidth,
                                    CGFloat minimumHeight) {
    if ([NSStringFromClass(view.class) isEqualToString:@"_ASDisplayView"] &&
        CGRectGetWidth(view.bounds) >= minimumWidth &&
        CGRectGetHeight(view.bounds) >= minimumHeight &&
        YTKACEIsDarkGraySurface(view.backgroundColor, view.traitCollection)) {
        view.backgroundColor = UIColor.blackColor;
        @try {
            id node = [view valueForKey:@"asyncdisplaykit_node"];
            [node setValue:UIColor.blackColor forKey:@"backgroundColor"];
        } @catch (__unused NSException *exception) {
        }
    }
    for (UIView *child in view.subviews) {
        YTKACEBlackenELMSurface(child, minimumWidth, minimumHeight);
    }
}

static void YTKACEStyleELM(UIViewController *controller) {
    if (!YTKACEOLEDActive(controller.traitCollection)) return;
    if (YTKACELiquidGlassAvailable() &&
        YTKACEFeatureEnabled(@"YTKACE.Preference.Glass.Menus")) return;
    UIView *root = controller.view;
    YTKACEBlackenELMSurface(root, MIN(CGRectGetWidth(root.bounds) * 0.9, 280.0), 40.0);
}

static void YTKACEStyleLegacyQualitySurface(UIViewController *controller) {
    if (!YTKACEOLEDActive(controller.traitCollection)) return;
    if (YTKACELiquidGlassAvailable() &&
        YTKACEFeatureEnabled(@"YTKACE.Preference.Glass.Menus")) return;
    UIView *root = controller.view;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSMutableArray<UILabel *> *labels = [NSMutableArray array];
        YTKACECollectQualityLabels(root, labels);
        NSUInteger qualityRows = 0;
        for (UILabel *label in labels) {
            if ([label.text rangeOfString:@"p"].location != NSNotFound) qualityRows++;
        }
        if (qualityRows < 2) return;
        UIView *surface = YTKACECommonAncestor(labels, root);
        if (surface == nil || surface == root) return;
        surface.backgroundColor = UIColor.blackColor;
        YTKACEBlackenQualitySurface(surface);
    });
}

static void YTKACEActionSheetWillAppear(id receiver, SEL selector, BOOL animated) {
    if (OriginalActionSheetWillAppear != NULL) {
        ((void (*)(id, SEL, BOOL))OriginalActionSheetWillAppear)(
            receiver, selector, animated);
    }
    if (![receiver isKindOfClass:UIViewController.class]) return;
    YTKACEStyleELM(receiver);
}

static void YTKACEActionSheetDidLayout(id receiver, SEL selector) {
    if (OriginalActionSheetDidLayout != NULL) {
        ((void (*)(id, SEL))OriginalActionSheetDidLayout)(receiver, selector);
    }
    if (![receiver isKindOfClass:UIViewController.class]) return;
    YTKACEStyleELM(receiver);
}

static void YTKACEActionSheetDidAppear(id receiver, SEL selector, BOOL animated) {
    if (OriginalActionSheetDidAppear != NULL) {
        ((void (*)(id, SEL, BOOL))OriginalActionSheetDidAppear)(
            receiver, selector, animated);
    }
    if (![receiver isKindOfClass:UIViewController.class]) return;
    YTKACEStyleLegacyQualitySurface(receiver);
}

// Some rows (Watch Later's, with their drag handles) are painted with YouTube's page background
// themselves instead of taking it from the palette above.
// The color goes straight to the row's layer, not through its view.
static IMP OriginalDisplayLayerSetBackground;

static BOOL YTKACEIsPageGray(CGColorRef color) {
    if (color == NULL || CGColorGetAlpha(color) < 0.99) return NO;
    const size_t count = CGColorGetNumberOfComponents(color);
    const CGFloat *parts = CGColorGetComponents(color);
    if (parts == NULL || (count != 2 && count != 4)) return NO;
    for (size_t index = 0; index + 1 < count; index++) {
        if (fabs(parts[index] - 15.0 / 255.0) > 0.002) return NO;
    }
    return YES;
}

static void YTKACEDisplayLayerSetBackground(CALayer *receiver, SEL selector, CGColorRef color) {
    if (YTKACEIsPageGray(color) && YTKACEOLEDActive(nil)) color = UIColor.blackColor.CGColor;
    ((void (*)(id, SEL, CGColorRef))OriginalDisplayLayerSetBackground)(receiver, selector, color);
}

void YTKACEInstallOLEDHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        YTKACEOLEDOriginals = [NSMutableDictionary dictionary];
    });

    for (NSString *selector in @[@"black0", @"black1", @"black2", @"black3", @"black4"]) {
        YTKACEInstallColorHook(@"YTColor", selector, YES);
    }

    NSArray<NSString *> *paletteSelectors = @[
        @"baseBackground",
        @"brandBackgroundPrimary",
        @"brandBackgroundSecondary",
        @"brandBackgroundSolid",
        @"brandSurfaceContainer",
        @"brandSurfaceContainerHigh",
        @"brandSurfaceContainerHighest",
        @"raisedBackground",
        @"staticBrandBlack",
        @"generalBackgroundA",
        @"generalBackgroundB",
        @"generalBackgroundC",
        @"menuBackground",
        @"dialogBackgroundColor",
        @"elevatedBackgroundColor"
    ];
    for (NSString *selector in paletteSelectors) {
        YTKACEInstallColorHook(@"YTCommonColorPalette", selector, NO);
        YTKACEInstallColorHook(@"YTCommonColorPalette", selector, YES);
    }

    YTKACEInstallInstanceHook(@"_ASDisplayLayer", @"setBackgroundColor:",
                              (IMP)YTKACEDisplayLayerSetBackground, &OriginalDisplayLayerSetBackground);
    YTKACEInstallInstanceHook(@"YTActionSheetDialogViewController",
                              @"viewWillAppear:",
                              (IMP)YTKACEActionSheetWillAppear,
                              &OriginalActionSheetWillAppear);
    YTKACEInstallInstanceHook(@"YTActionSheetDialogViewController",
                              @"viewDidLayoutSubviews",
                              (IMP)YTKACEActionSheetDidLayout,
                              &OriginalActionSheetDidLayout);
    YTKACEInstallInstanceHook(@"YTActionSheetDialogViewController",
                              @"viewDidAppear:",
                              (IMP)YTKACEActionSheetDidAppear,
                              &OriginalActionSheetDidAppear);
    YTKACEInstallInstanceHook(@"YTAppViewController",
                              @"traitCollectionDidChange:",
                              (IMP)YTKACEAppTraitChanged,
                              &OriginalAppTraitChanged);
    YTKACEInstallInstanceHook(@"YTAppViewController",
                              @"preferredStatusBarStyle",
                              (IMP)YTKACEAppStatusBarStyle,
                              &OriginalAppStatusBarStyle);
}
