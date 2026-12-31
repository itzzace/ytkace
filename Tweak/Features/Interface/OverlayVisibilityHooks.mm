#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../../UI/OverlayButtonHost.h"

#import <objc/message.h>
#import "../Downloads/DownloadLog.h"
#import <objc/runtime.h>
extern "C" NSArray<NSString *> *YTKACEFullscreenBarNames(void);
#import <math.h>

static const void *YTKACEOverlayHiddenAssociation = &YTKACEOverlayHiddenAssociation;
static const void *YTKACEOverlayForcedAssociation = &YTKACEOverlayForcedAssociation;
static const void *YTKACEOverlayEnabledAssociation = &YTKACEOverlayEnabledAssociation;
static const void *YTKACEOverlayTransformAssociation = &YTKACEOverlayTransformAssociation;
static const void *YTKACEDoubleTapAssociation = &YTKACEDoubleTapAssociation;
static const void *YTKACEPrevNextParentAssociation = &YTKACEPrevNextParentAssociation;
static const void *YTKACEProductHiddenAssociation = &YTKACEProductHiddenAssociation;
static const void *YTKACETimelyShelfProductAssociation = &YTKACETimelyShelfProductAssociation;
static const NSInteger YTKACETimelyShelfStateHidden = 2;
static IMP OriginalVideoOverlayLayout;
static IMP OriginalShouldHidePreviousButton;
static IMP OriginalShouldHideNextButton;
static IMP OriginalSetPreviousButtonEnabled;
static IMP OriginalSetNextButtonEnabled;
static IMP OriginalDidUpdatePlayerOverlayContent;
static IMP OriginalHasProductsInVideoOverlay;
static IMP OriginalProductsInVideoOverlay;
static IMP OriginalProductPillOverlayDidAddSubview;
static IMP OriginalProductPillControlsDidAddSubview;
static IMP OriginalTimelyShelfDidInsert;
static IMP OriginalTimelyShelfDidUpdate;
static IMP OriginalUpdateTimelyShelfOverlay;
static IMP OriginalUpdateTimelyShelfStateWith;
static IMP OriginalTimelyShelfFrame;
static IMP OriginalTimelyShelfHeightVC;
static IMP OriginalTimelyShelfHeightBar;
static IMP OriginalTimelyShelfHeightInput;
static IMP OriginalPlayerBarShouldShow;
static IMP OriginalAutonavShowEndscreen;
static IMP OriginalWatermarkNodeApply;
static const void *YTKACEWatermarkNodeAssociation = &YTKACEWatermarkNodeAssociation;

static NSUInteger YTKACEProductHiddenCount = 0;

static void YTKACESweepProductViews(UIView *root, BOOL hide);
static void YTKACEApplyProductVisibility(UIView *root);

static BOOL YTKACEOverlayPreference(NSString *key) {
    return YTKACEFeatureEnabled(key);
}

static NSString *YTKACEOverlayToken(UIView *view) {
    return [[NSString stringWithFormat:@"%@ %@ %@",
             NSStringFromClass(view.class),
             view.accessibilityIdentifier ?: @"",
             view.accessibilityLabel ?: @""] lowercaseString];
}

static BOOL YTKACEOverlayTokenMatches(NSString *token,
                                      NSArray<NSString *> *needles) {
    for (NSString *needle in needles) {
        if ([token containsString:needle]) {
            return YES;
        }
    }
    return NO;
}

static NSArray<NSString *> *YTKACEPreviousNextTokens(void) {
    return @[
        @"id.player.previous.button", @"id.player.next.button",
        @"previous.button", @"next.button",
        @"previousbutton", @"nextbutton", @"previous_button", @"next_button",
        @"previous button", @"next button", @"skipprevious", @"skipnext",
        @"replaynextbutton", @"replay_next_button"
    ];
}

static void YTKACESetPreviousNextContainerEnabled(UIView *view, BOOL enabled) {
    if (view == nil) return;
    NSDictionary *baseline = objc_getAssociatedObject(view,
                                                       YTKACEPrevNextParentAssociation);
    if (!enabled) {
        if (baseline == nil) {
            baseline = @{@"interaction": @(view.userInteractionEnabled),
                         @"alpha": @(view.alpha)};
            objc_setAssociatedObject(view, YTKACEPrevNextParentAssociation,
                                     baseline, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        view.userInteractionEnabled = NO;
        view.alpha = 0.35;
    } else if (baseline != nil) {
        view.userInteractionEnabled = [baseline[@"interaction"] boolValue];
        view.alpha = [baseline[@"alpha"] doubleValue];
        objc_setAssociatedObject(view, YTKACEPrevNextParentAssociation, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void YTKACESetOverlayHidden(UIView *view, BOOL hidden) {
    if (view == nil ||
        [view.accessibilityIdentifier hasPrefix:@"YTKACE"]) {
        return;
    }

    NSNumber *baseline = objc_getAssociatedObject(
        view,
        YTKACEOverlayHiddenAssociation
    );
    if (hidden) {
        if (baseline == nil) {
            objc_setAssociatedObject(view,
                                     YTKACEOverlayHiddenAssociation,
                                     @(view.hidden),
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        view.hidden = YES;
        view.userInteractionEnabled = NO;
    } else if (baseline != nil) {
        view.hidden = baseline.boolValue;
        view.userInteractionEnabled = YES;
        objc_setAssociatedObject(view,
                                 YTKACEOverlayHiddenAssociation,
                                 nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static UIView *YTKACEOverlayIvarView(id owner, const char *ivarName) {
    Ivar ivar = class_getInstanceVariable(object_getClass(owner), ivarName);
    return object_getIvar(owner, ivar);
}

static void YTKACEApplyPreviousNextVisibility(id controlsOverlay, BOOL hidden) {
    YTKACESetOverlayHidden(
        YTKACEOverlayIvarView(controlsOverlay, "_previousButtonView"), hidden);
    YTKACESetOverlayHidden(
        YTKACEOverlayIvarView(controlsOverlay, "_nextButtonView"), hidden);
    YTKACESetOverlayHidden(
        YTKACEOverlayIvarView(controlsOverlay, "_previousButtonViewFrostedGlassView"),
        hidden);
    YTKACESetOverlayHidden(
        YTKACEOverlayIvarView(controlsOverlay, "_nextButtonViewFrostedGlassView"),
        hidden);
}

static BOOL YTKACEIsDarkOverlayView(UIView *view) {
    UIView *root = view.superview;
    if (view.class != UIView.class ||
        ![NSStringFromClass(root.class)
            isEqualToString:@"YTMainAppVideoPlayerOverlayView"] ||
        fabs(CGRectGetWidth(view.bounds) - CGRectGetWidth(root.bounds)) >= 2.0 ||
        fabs(CGRectGetHeight(view.bounds) - CGRectGetHeight(root.bounds)) >= 2.0) {
        return NO;
    }
    NSUInteger index = [root.subviews indexOfObjectIdenticalTo:view];
    if (index == NSNotFound || index + 1 >= root.subviews.count) return NO;
    return [NSStringFromClass(root.subviews[index + 1].class)
        isEqualToString:@"YTMainAppVideoOverlayAccessibilityGlassContainerView"];
}

static BOOL YTKACEMatchesAncestorButton(UIView *view, NSString *accessor) {
    SEL selector = NSSelectorFromString(accessor);
    for (UIView *ancestor = view.superview; ancestor != nil;
         ancestor = ancestor.superview) {
        if (![ancestor respondsToSelector:selector]) continue;
        UIView *button = ((id (*)(id, SEL))objc_msgSend)(ancestor, selector);
        if (![button isKindOfClass:UIView.class]) return NO;
        return button == view || [view isDescendantOfView:button];
    }
    return NO;
}

static BOOL YTKACEOverlayShouldHide(UIView *view) {
    NSString *token = YTKACEOverlayToken(view);
    if (YTKACEOverlayPreference(@"YTKACE.Preference.Overlay.DimmingRemoved") &&
        YTKACEIsDarkOverlayView(view)) {
        return YES;
    }
    if (YTKACEOverlayPreference(@"YTKACE.Preference.Overlay.QuickActionsHidden") &&
        YTKACEOverlayTokenMatches(token, @[
            @"quickaction", @"quick_action", @"actionbar", @"action_bar"
        ])) {
        return YES;
    }
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.ContinueWatchingDisabled") &&
        YTKACEOverlayTokenMatches(token, @[
            @"continuewatching", @"continue_watching"
        ])) {
        return YES;
    }
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.AutoplayHidden") &&
        YTKACEOverlayTokenMatches(token, @[@"autoplay", @"autonav"])) {
        return YES;
    }
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.CaptionsButtonHidden") &&
        YTKACEOverlayTokenMatches(token, @[@"caption", @"subtitle", @"closedcaption"])) {
        return YES;
    }
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.CastHidden") &&
        (YTKACEOverlayTokenMatches(token, @[@"cast", @"airplay", @"routebutton"]) ||
         YTKACEMatchesAncestorButton(view, @"playbackRouteButton"))) {
        return YES;
    }
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.WatermarkHidden") &&
        YTKACEOverlayTokenMatches(token, @[@"watermark", @"branding"])) {
        return YES;
    }
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.InfoCardsHidden") &&
        YTKACEOverlayTokenMatches(token, @[@"infocard", @"info_card", @"cardsbutton"])) {
        return YES;
    }
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.EndScreenHidden") &&
        YTKACEOverlayTokenMatches(token, @[@"endscreen", @"end_screen"])) {
        return YES;
    }
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.PlayPauseHidden") &&
        YTKACEOverlayTokenMatches(token, @[@"playpause", @"play_pause"])) {
        return YES;
    }
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.MoreButtonHidden") &&
        YTKACEOverlayTokenMatches(token, @[@"overflowbutton", @"settingsbutton", @"morebutton"])) {
        return YES;
    }
    return NO;
}

static id YTKACEProductOverlayModelValue(id object, NSString *key) {
    if (object == nil || key.length == 0) return nil;
    @try {
        SEL selector = NSSelectorFromString(key);
        if ([object respondsToSelector:selector]) {
            return ((id (*)(id, SEL))objc_msgSend)(object, selector);
        }
        return [object valueForKey:key];
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static BOOL YTKACEProductOverlayBoolValue(id object, NSString *key) {
    if (object == nil || key.length == 0) return NO;
    @try {
        return [[object valueForKey:key] boolValue];
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

static BOOL YTKACEIsProductOverlayIdentifier(NSString *identifier) {
    if (identifier.length == 0) return NO;
    NSString *token = [identifier lowercaseString];
    if ([token isEqualToString:@"player_overlay_product_in_video"]) return YES;
    if ([token containsString:@"player_overlay"] &&
        [token containsString:@"product"]) {
        return YES;
    }
    return NO;
}

static BOOL YTKACEIsTimelyShelfOverlayIdentifier(NSString *identifier) {
    if (identifier.length == 0) return NO;
    NSString *token = [identifier lowercaseString];
    if ([token isEqualToString:@"player_overlay_timely_shelf"]) return YES;
    if ([token containsString:@"player_overlay"] &&
        [token containsString:@"timely_shelf"]) {
        return YES;
    }
    return NO;
}

static BOOL YTKACEProductPayloadMatches(id object) {
    if (object == nil || [object isKindOfClass:UIView.class]) return NO;
    for (NSString *key in @[@"productsInVideoOverlayRenderer",
                            @"productsInVideoEntity",
                            @"productsInVideoEntityModel",
                            @"productCard",
                            @"shoppingAdInfoCardContentRenderer",
                            @"infoCardProduct"]) {
        if (YTKACEProductOverlayModelValue(object, key) != nil) return YES;
    }
    if (YTKACEProductOverlayBoolValue(object, @"hasProductCard")) {
        return YES;
    }
    if (YTKACEProductOverlayBoolValue(
            object, @"hasShoppingAdInfoCardContentRenderer")) {
        return YES;
    }
    NSString *classToken = [NSStringFromClass([object class]) lowercaseString];
    if (classToken.length != 0 &&
        ([classToken containsString:@"productsinvideo"] ||
         [classToken containsString:@"productinvideo"] ||
         [classToken containsString:@"infocardproduct"] ||
         [classToken containsString:@"shoppingadinfocard"])) {
        return YES;
    }
    return NO;
}

static BOOL YTKACETimelyShelfShoppingPayloadMatches(id object) {
    if (object == nil || [object isKindOfClass:UIView.class]) return NO;
    if (YTKACEProductPayloadMatches(object)) return YES;
    for (NSString *key in @[@"taggedProducts",
                            @"creatorProduct",
                            @"shoppingData"]) {
        if (YTKACEProductOverlayModelValue(object, key) != nil) return YES;
    }
    if (YTKACEProductOverlayBoolValue(object, @"hasTaggedProducts")) {
        return YES;
    }
    NSString *classToken = [NSStringFromClass([object class]) lowercaseString];
    if (classToken.length != 0 &&
        ([classToken containsString:@"shopping"] ||
         [classToken containsString:@"taggedproduct"] ||
         [classToken containsString:@"creatorproduct"] ||
         [classToken containsString:@"merchandise"])) {
        return YES;
    }
    for (NSString *key in @[@"overlayIdentifier", @"elementIdentifier"]) {
        id raw = YTKACEProductOverlayModelValue(object, key);
        if ([raw isKindOfClass:NSString.class] &&
            [[raw lowercaseString] containsString:@"shopping"]) {
            return YES;
        }
    }
    return NO;
}

static id YTKACETimelyShelfElementsRenderer(id overlay) {
    id controller =
        YTKACEProductOverlayModelValue(overlay, @"elementsOverlayViewController");
    return YTKACEProductOverlayModelValue(controller, @"renderer");
}

static BOOL YTKACETimelyShelfElementsShopping(id overlay) {
    NSData *data = YTKACEProductOverlayModelValue(
        YTKACETimelyShelfElementsRenderer(overlay), @"data");
    if (![data isKindOfClass:NSData.class] || data.length == 0) return NO;
    NSData *marker =
        [@"shopping_timely_shelf" dataUsingEncoding:NSASCIIStringEncoding];
    return [data rangeOfData:marker
                     options:0
                       range:NSMakeRange(0, data.length)].location != NSNotFound;
}

BOOL YTKACEProductOverlayMatches(id overlay) {
    if (overlay == nil) return NO;
    NSString *identifier =
        YTKACEProductOverlayModelValue(overlay, @"overlayIdentifier");
    if ([identifier isKindOfClass:NSString.class] &&
        YTKACEIsProductOverlayIdentifier(identifier)) {
        return YES;
    }
    if (YTKACEProductPayloadMatches(overlay)) return YES;
    id renderer = YTKACEProductOverlayModelValue(overlay, @"renderer");
    if (renderer == overlay) renderer = nil;
    NSString *rendererIdentifier = nil;
    if (renderer != nil) {
        rendererIdentifier =
            YTKACEProductOverlayModelValue(renderer, @"overlayIdentifier");
        if ([rendererIdentifier isKindOfClass:NSString.class] &&
            YTKACEIsProductOverlayIdentifier(rendererIdentifier)) {
            return YES;
        }
        if (YTKACEProductPayloadMatches(renderer)) return YES;
    }
    BOOL timely =
        ([identifier isKindOfClass:NSString.class] &&
         YTKACEIsTimelyShelfOverlayIdentifier(identifier)) ||
        ([rendererIdentifier isKindOfClass:NSString.class] &&
         YTKACEIsTimelyShelfOverlayIdentifier(rendererIdentifier));
    if (timely &&
        (YTKACETimelyShelfShoppingPayloadMatches(overlay) ||
         (renderer != nil && YTKACETimelyShelfShoppingPayloadMatches(renderer)) ||
         YTKACETimelyShelfElementsShopping(overlay))) {
        return YES;
    }
    return NO;
}

static BOOL YTKACEShouldDropProductOverlay(id overlay) {
    return YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.ProductsHidden") &&
        YTKACEProductOverlayMatches(overlay);
}

static void YTKACEForwardProductOverlay(id receiver, SEL selector,
                                         id provider, id overlay,
                                         IMP original) {
    if (YTKACEShouldDropProductOverlay(overlay)) return;
    if (original != NULL) {
        ((void (*)(id, SEL, id, id))original)(
            receiver, selector, provider, overlay);
    }
}

static void YTKACEProductPillDidAddSubviewHook(UIView *receiver, SEL selector,
                                                UIView *subview) {
    static Class controlsClass;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        controlsClass = NSClassFromString(@"YTMainAppControlsOverlayView");
    });
    IMP original = (controlsClass != Nil &&
                    [receiver isKindOfClass:controlsClass])
        ? OriginalProductPillControlsDidAddSubview
        : OriginalProductPillOverlayDidAddSubview;
    if (original != NULL) {
        ((void (*)(id, SEL, id))original)(receiver, selector, subview);
    }
    YTKACEApplyProductVisibility(subview);
}

static NSArray<NSString *> *YTKACEProductPillTokens(void) {
    static NSArray<NSString *> *tokens;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        tokens = @[
            @"product_in_video", @"products_in_video",
            @"tagged_product", @"creator_product",
            @"shopping", @"merchandise",
            @"products", @"tagged"
        ];
    });
    return tokens;
}

// "product" only as the start of a word: labels are localized, and Spanish
// "reproductor" (the player's gear is "Configuración del reproductor")
// would otherwise hide it.
static BOOL YTKACEProductTokenHasBareProduct(NSString *token) {
    NSUInteger start = 0;
    while (start < token.length) {
        const NSRange found = [token rangeOfString:@"product" options:0
                                             range:NSMakeRange(start, token.length - start)];
        if (found.location == NSNotFound) return NO;
        start = NSMaxRange(found);
        if (found.location > 0 &&
            [NSCharacterSet.letterCharacterSet characterIsMember:[token characterAtIndex:found.location - 1]]) {
            continue;
        }
        NSString *rest = [token substringFromIndex:found.location];
        if ([rest hasPrefix:@"production"] || [rest hasPrefix:@"producer"] || [rest hasPrefix:@"productivity"]) continue;
        return YES;
    }
    return NO;
}

static BOOL YTKACEViewLooksLikeProductPill(UIView *view) {
    if (view == nil) return NO;
    // YouTube's own player buttons are never product pills.
    NSString *identifier = view.accessibilityIdentifier;
    if ([identifier hasPrefix:@"id.player."] || [identifier hasPrefix:@"id.autoplay."] ||
        [identifier hasPrefix:@"id.mdx."]) {
        return NO;
    }
    NSString *token = YTKACEOverlayToken(view);
    return YTKACEOverlayTokenMatches(token, YTKACEProductPillTokens()) ||
        YTKACEProductTokenHasBareProduct(token);
}

static void YTKACEProductHiddenCounted(UIView *view, BOOL willHide) {
    NSNumber *baseline = objc_getAssociatedObject(
        view, YTKACEProductHiddenAssociation);
    if (willHide) {
        if (baseline == nil && !view.hidden) YTKACEProductHiddenCount++;
    } else if (baseline != nil) {
        if (YTKACEProductHiddenCount > 0) YTKACEProductHiddenCount--;
    }
}

static BOOL YTKACEProductTokenInString(NSString *string) {
    if (string.length == 0) return NO;
    NSString *token = [string lowercaseString];
    return YTKACEOverlayTokenMatches(token, YTKACEProductPillTokens()) ||
        YTKACEProductTokenHasBareProduct(token);
}

static void YTKACEProductSetHidden(UIView *view, BOOL hidden) {
    if (view == nil ||
        [view.accessibilityIdentifier hasPrefix:@"YTKACE"]) {
        return;
    }

    NSNumber *baseline = objc_getAssociatedObject(
        view,
        YTKACEProductHiddenAssociation
    );
    if (hidden) {
        if (baseline == nil) {
            objc_setAssociatedObject(view,
                                     YTKACEProductHiddenAssociation,
                                     @(view.hidden),
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        view.hidden = YES;
        view.userInteractionEnabled = NO;
    } else if (baseline != nil) {
        view.hidden = baseline.boolValue;
        view.userInteractionEnabled = YES;
        objc_setAssociatedObject(view,
                                 YTKACEProductHiddenAssociation,
                                 nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static UIView *YTKACEFindForeignTextExcept(UIView *view, UIView *skip,
                                               NSUInteger depth) {
    if (view == nil || view == skip || depth > 4) return nil;
    if (view.hidden) return nil;
    if (depth == 0) {
        if (!YTKACEProductTokenInString(view.accessibilityLabel) &&
            view.accessibilityLabel.length > 1) {
            return view;
        }
    } else {
        if (YTKACEProductTokenInString(view.accessibilityLabel)) {
            return nil;
        }
        if (view.accessibilityLabel.length > 1) return view;
    }
    if (depth > 0) {
        if ([view isKindOfClass:UILabel.class]) {
            if (!YTKACEProductTokenInString(((UILabel *)view).text) &&
                ((UILabel *)view).text.length > 1) {
                return view;
            }
        } else if ([view isKindOfClass:UIButton.class]) {
            UIButton *button = (UIButton *)view;
            if (!YTKACEProductTokenInString(button.currentTitle) &&
                button.currentTitle.length > 1) {
                return view;
            }
            if (!YTKACEProductTokenInString(button.accessibilityIdentifier) &&
                button.accessibilityIdentifier.length > 1) {
                return view;
            }
        } else if ([view isKindOfClass:UIControl.class]) {
            if (!YTKACEProductTokenInString(view.accessibilityIdentifier) &&
                view.accessibilityIdentifier.length > 1) {
                return view;
            }
        }
    }
    for (UIView *subview in view.subviews) {
        UIView *found = YTKACEFindForeignTextExcept(subview, skip, depth + 1);
        if (found != nil) return found;
    }
    return nil;
}

static void YTKACEHideProductPill(UIView *pill, BOOL hide) {
    YTKACEProductHiddenCounted(pill, hide);
    YTKACEProductSetHidden(pill, hide);
    if (!hide) return;
    UIView *child = pill;
    for (NSUInteger level = 0; level < 4; level++) {
        UIView *parent = child.superview;
        if (parent == nil || parent == child) break;
        NSString *parentClass = NSStringFromClass(parent.class);
        if ([parentClass containsString:@"VideoPlayerOverlay"] ||
            [parentClass containsString:@"ControlsOverlay"]) {
            break;
        }
        CGFloat h = CGRectGetHeight(parent.bounds);
        if (h <= 0.5 || h > 320.0) {
            if (!YTKACEViewLooksLikeProductPill(parent)) break;
        }
        if (YTKACEFindForeignTextExcept(parent, child, 0) != nil) break;
        YTKACEProductHiddenCounted(parent, YES);
        YTKACEProductSetHidden(parent, YES);
        child = parent;
    }
    if (child.superview != nil) {
        [child.superview setNeedsLayout];
    }
}

static void YTKACESetOverlayForcedVisible(UIView *view, BOOL forced) {
    NSDictionary *baseline = objc_getAssociatedObject(
        view,
        YTKACEOverlayForcedAssociation
    );
    if (forced) {
        if (baseline == nil) {
            baseline = @{@"hidden": @(view.hidden), @"alpha": @(view.alpha)};
            objc_setAssociatedObject(view,
                                     YTKACEOverlayForcedAssociation,
                                     baseline,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        view.hidden = NO;
        view.alpha = 1.0;
    } else if (baseline != nil) {
        view.hidden = [baseline[@"hidden"] boolValue];
        view.alpha = [baseline[@"alpha"] doubleValue];
        objc_setAssociatedObject(view,
                                 YTKACEOverlayForcedAssociation,
                                 nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void YTKACEApplyOverlayBehavior(UIView *view) {
    NSString *token = YTKACEOverlayToken(view);
    BOOL playPause = YTKACEOverlayTokenMatches(token, @[
        @"playpause", @"play_pause", @"playbackbutton"
    ]);
    BOOL control = [view isKindOfClass:UIControl.class] ||
        YTKACEOverlayTokenMatches(token, @[@"control", @"button"]);
    BOOL force = (YTKACEOverlayPreference(@"YTKACE.Preference.Overlay.AlwaysShowPlayPause") && playPause) ||
        (YTKACEOverlayPreference(@"YTKACE.Preference.Overlay.AlwaysShowControls") && control);
    YTKACESetOverlayForcedVisible(view, force);

    BOOL previousNext = YTKACEOverlayTokenMatches(
        token, YTKACEPreviousNextTokens());
    BOOL disablePreviousNext = YTKACEOverlayPreference(
        @"YTKACE.Preference.Overlay.PreviousNextDisabled");
    if ([view isKindOfClass:UIControl.class]) {
        UIControl *controlView = (UIControl *)view;
        NSNumber *baseline = objc_getAssociatedObject(
            view,
            YTKACEOverlayEnabledAssociation
        );
        if (disablePreviousNext && previousNext) {
            if (baseline == nil) {
                objc_setAssociatedObject(view,
                                         YTKACEOverlayEnabledAssociation,
                                         @(controlView.enabled),
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            controlView.enabled = NO;
            controlView.alpha = 0.35;
        } else if (baseline != nil) {
            controlView.enabled = baseline.boolValue;
            controlView.alpha = 1.0;
            objc_setAssociatedObject(view,
                                     YTKACEOverlayEnabledAssociation,
                                     nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    if (previousNext) {
        UIView *container = view.superview;
        if ([NSStringFromClass(container.class)
                containsString:@"TransportControlsButtonView"]) {
            YTKACESetPreviousNextContainerEnabled(container,
                                                   !disablePreviousNext);
        }
    }

    NSValue *transform = objc_getAssociatedObject(
        view,
        YTKACEOverlayTransformAssociation
    );
    if (YTKACEOverlayPreference(@"YTKACE.Preference.Overlay.CompactPreviousNext") && previousNext) {
        if (transform == nil) {
            objc_setAssociatedObject(view,
                                     YTKACEOverlayTransformAssociation,
                                     [NSValue valueWithCGAffineTransform:view.transform],
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        view.transform = CGAffineTransformScale(
            transform != nil ? transform.CGAffineTransformValue : view.transform,
            0.78,
            0.78
        );
    } else if (transform != nil) {
        view.transform = transform.CGAffineTransformValue;
        objc_setAssociatedObject(view,
                                 YTKACEOverlayTransformAssociation,
                                 nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    for (UIGestureRecognizer *recognizer in view.gestureRecognizers) {
        if (![recognizer isKindOfClass:UITapGestureRecognizer.class] ||
            ((UITapGestureRecognizer *)recognizer).numberOfTapsRequired < 2) {
            continue;
        }
        NSNumber *baseline = objc_getAssociatedObject(
            recognizer,
            YTKACEDoubleTapAssociation
        );
        if (YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.DoubleTapDisabled")) {
            if (baseline == nil) {
                objc_setAssociatedObject(recognizer,
                                         YTKACEDoubleTapAssociation,
                                         @(recognizer.enabled),
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            recognizer.enabled = NO;
        } else if (baseline != nil) {
            recognizer.enabled = baseline.boolValue;
            objc_setAssociatedObject(recognizer,
                                     YTKACEDoubleTapAssociation,
                                     nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
}

static void YTKACEApplyOverlayTree(UIView *view) {
    YTKACEApplyOverlayBehavior(view);
    YTKACESetOverlayHidden(view, YTKACEOverlayShouldHide(view));
    for (UIView *subview in view.subviews) {
        YTKACEApplyOverlayTree(subview);
    }
}

static void YTKACEApplyOverlaySelectors(id overlay) {
    NSDictionary<NSString *, NSString *> *selectors = @{
        @"autoplaySwitch": @"YTKACE.Preference.Overlay.AutoplayHidden",
        @"autoplayButton": @"YTKACE.Preference.Overlay.AutoplayHidden",
        @"captionsButton": @"YTKACE.Preference.Overlay.CaptionsButtonHidden",
        @"closedCaptionsButton": @"YTKACE.Preference.Overlay.CaptionsButtonHidden",
        @"castButton": @"YTKACE.Preference.Overlay.CastHidden",
        @"playbackRouteButton": @"YTKACE.Preference.Overlay.CastHidden",
        @"closedCaptionsOrSubtitlesButton": @"YTKACE.Preference.Overlay.CaptionsButtonHidden",
        @"infoCardButton": @"YTKACE.Preference.Overlay.InfoCardsHidden",
        @"watermarkView": @"YTKACE.Preference.Overlay.WatermarkHidden",
        @"featuredChannelWatermarkImageView": @"YTKACE.Preference.Overlay.WatermarkHidden",
        @"endscreenView": @"YTKACE.Preference.Overlay.EndScreenHidden",
        @"creatorEndscreenView": @"YTKACE.Preference.Overlay.EndScreenHidden",
        @"playPauseButton": @"YTKACE.Preference.Overlay.PlayPauseHidden",
        @"overflowButton": @"YTKACE.Preference.Overlay.MoreButtonHidden",
        @"settingsButton": @"YTKACE.Preference.Overlay.MoreButtonHidden"
    };
    for (NSString *name in selectors) {
        SEL selector = NSSelectorFromString(name);
        if (![overlay respondsToSelector:selector]) {
            continue;
        }
        id value = ((id (*)(id, SEL))objc_msgSend)(overlay, selector);
        if ([value isKindOfClass:UIView.class]) {
            YTKACESetOverlayHidden(value,
                                   YTKACEFeatureEnabled(selectors[name]));
        }
    }
}

static void YTKACESweepProductViews(UIView *root, BOOL hide) {
    if (root == nil) return;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count != 0) {
        UIView *view = stack.lastObject;
        [stack removeLastObject];
        if (view.hidden &&
            objc_getAssociatedObject(view,
                                     YTKACEProductHiddenAssociation) != nil) {
            if (!hide) {
                YTKACEProductHiddenCounted(view, NO);
                YTKACEProductSetHidden(view, NO);
            } else {
                continue;
            }
        }
        if (hide && YTKACEViewLooksLikeProductPill(view)) {
            YTKACEHideProductPill(view, YES);
            continue;
        }
        if (!hide &&
            objc_getAssociatedObject(view,
                                     YTKACEProductHiddenAssociation) != nil) {
            YTKACEProductHiddenCounted(view, NO);
            YTKACEProductSetHidden(view, NO);
        }
        [stack addObjectsFromArray:view.subviews];
    }
}

static void YTKACEApplyProductVisibility(UIView *root) {
    if (root == nil) return;
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.ProductsHidden")) {
        YTKACESweepProductViews(root, YES);
    } else if (YTKACEProductHiddenCount > 0) {
        YTKACESweepProductViews(root, NO);
        if (YTKACEProductHiddenCount > 0) {
            YTKACEProductHiddenCount = 0;
        }
    }
}

BOOL YTKACEProductIdentifierMatches(NSString *identifier) {
    if (identifier.length == 0) return NO;
    return YTKACEProductTokenInString(identifier);
}

static id YTKACEElementsValue(id object, NSString *selectorName) {
    SEL selector = NSSelectorFromString(selectorName);
    if (object == nil || ![object respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static BOOL YTKACENodeIsInVideoSubtitle(id node) {
    id controller = YTKACEElementsValue(node, @"nodeController");
    for (NSUInteger depth = 0; controller != nil && depth < 8; depth++) {
        id component = YTKACEElementsValue(controller, @"owningComponent");
        if (component != nil) {
            NSString *uri = [YTKACEElementsValue(component, @"templateURI") description];
            return [uri hasPrefix:@"video_subtitle.eml"];
        }
        controller = YTKACEElementsValue(controller, @"parent");
    }
    return NO;
}

static BOOL YTKACESubtitleSeparatorCharacter(unichar character, BOOL *bullet) {
    if (character == 0x2022 || character == 0x00B7) {
        *bullet = YES;
        return YES;
    }
    return [NSCharacterSet.whitespaceCharacterSet characterIsMember:character];
}

static NSArray<NSValue *> *YTKACESubtitleSeparators(NSString *string) {
    NSMutableArray<NSValue *> *separators = [NSMutableArray array];
    NSUInteger length = string.length;
    for (NSUInteger index = 0; index < length;) {
        BOOL bullet = NO;
        NSUInteger start = index;
        while (index < length &&
               YTKACESubtitleSeparatorCharacter([string characterAtIndex:index], &bullet)) {
            index++;
        }
        if (index == start) {
            index++;
            continue;
        }
        if (index - start >= 2 || bullet) {
            [separators addObject:[NSValue valueWithRange:NSMakeRange(start, index - start)]];
        }
    }
    return separators;
}

static BOOL YTKACEIsProductCount(NSString *segment) {
    NSString *text = [segment lowercaseString];
    if (text.length == 0 ||
        ![NSCharacterSet.decimalDigitCharacterSet characterIsMember:[text characterAtIndex:0]] ||
        !YTKACEProductTokenHasBareProduct(text)) {
        return NO;
    }
    NSArray<NSString *> *words = [text componentsSeparatedByCharactersInSet:
        NSCharacterSet.whitespaceCharacterSet];
    return words.count <= 2;
}

NSAttributedString *YTKACESubtitleWithoutProductCount(id node, NSAttributedString *text) {
    if (![text isKindOfClass:NSAttributedString.class] || text.length == 0 ||
        [text.string rangeOfString:@"product"
                           options:NSCaseInsensitiveSearch].location == NSNotFound ||
        !YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.ProductsHidden")) {
        return text;
    }
    NSString *string = text.string;
    NSArray<NSValue *> *separators = YTKACESubtitleSeparators(string);
    NSMutableArray<NSValue *> *pieces = [NSMutableArray array];
    NSMutableIndexSet *counts = [NSMutableIndexSet indexSet];
    NSMutableIndexSet *gaps = [NSMutableIndexSet indexSet];
    NSUInteger start = 0;
    for (NSUInteger slot = 0; slot <= separators.count; slot++) {
        NSRange separator = slot < separators.count ? separators[slot].rangeValue
                                                    : NSMakeRange(string.length, 0);
        NSRange segment = NSMakeRange(start, separator.location - start);
        if (segment.length != 0) {
            if (YTKACEIsProductCount([string substringWithRange:segment])) {
                [counts addIndex:pieces.count];
            }
            [pieces addObject:[NSValue valueWithRange:segment]];
        }
        if (separator.length != 0) {
            [gaps addIndex:pieces.count];
            [pieces addObject:[NSValue valueWithRange:separator]];
        }
        start = NSMaxRange(separator);
    }
    if (counts.count == 0 || !YTKACENodeIsInVideoSubtitle(node)) return text;

    NSMutableAttributedString *filtered = [NSMutableAttributedString new];
    BOOL leading = separators.count != 0 && separators.firstObject.rangeValue.location == 0;
    BOOL kept = NO;
    NSRange pending = NSMakeRange(NSNotFound, 0);
    for (NSUInteger index = 0; index < pieces.count; index++) {
        NSRange range = pieces[index].rangeValue;
        if ([gaps containsIndex:index]) {
            pending = range;
            continue;
        }
        if ([counts containsIndex:index]) continue;
        if (pending.location != NSNotFound && (kept || leading)) {
            [filtered appendAttributedString:[text attributedSubstringFromRange:pending]];
        }
        [filtered appendAttributedString:[text attributedSubstringFromRange:range]];
        kept = YES;
        pending = NSMakeRange(NSNotFound, 0);
    }
    BOOL trailing = separators.count != 0 &&
        NSMaxRange(separators.lastObject.rangeValue) == string.length;
    if (trailing && pending.location != NSNotFound && (kept || leading)) {
        [filtered appendAttributedString:[text attributedSubstringFromRange:pending]];
    }
    return filtered;
}

static IMP OriginalTextNodeSetNodeController;

static void YTKACETextNodeSetNodeController(id receiver, SEL selector, id controller) {
    if (OriginalTextNodeSetNodeController != NULL) {
        ((void (*)(id, SEL, id))OriginalTextNodeSetNodeController)(receiver, selector,
                                                                   controller);
    }
    NSAttributedString *text = YTKACEElementsValue(receiver, @"attributedText");
    NSAttributedString *filtered = YTKACESubtitleWithoutProductCount(receiver, text);
    if (filtered != text) {
        ((void (*)(id, SEL, id))objc_msgSend)(
            receiver, NSSelectorFromString(@"setAttributedText:"), filtered);
    }
}

BOOL YTKACEViewIsInsidePlayerOverlay(UIView *view) {
    NSUInteger depth = 0;
    for (UIView *node = view; node != nil && depth < 12;
         node = node.superview, depth++) {
        NSString *className = NSStringFromClass(node.class);
        if ([className isEqualToString:@"YTMainAppVideoPlayerOverlayView"] ||
            [className isEqualToString:@"YTMainAppControlsOverlayView"]) {
            return YES;
        }
    }
    return NO;
}

void YTKACEHideProductSubtree(UIView *root) {
    if (root == nil || !YTKACEViewIsInsidePlayerOverlay(root)) return;
    YTKACESweepProductViews(root, YES);
}

static void YTKACEVideoOverlayLayout(UIView *receiver, SEL selector) {
    if (OriginalVideoOverlayLayout != NULL) {
        ((void (*)(id, SEL))OriginalVideoOverlayLayout)(receiver, selector);
    }
    if (YTKACEOverlayLayoutCanWait(receiver)) return;
    YTKACEApplyOverlaySelectors(receiver);
    YTKACEApplyProductVisibility(receiver);
    if (YTKACEOverlayPreference(@"YTKACE.Preference.Overlay.DimmingRemoved")) {
        for (UIView *subview in receiver.subviews) {
            if (YTKACEIsDarkOverlayView(subview)) {
                YTKACESetOverlayHidden(subview, YES);
            }
        }
    }
}

static void YTKACEDidUpdatePlayerOverlayContent(id receiver, SEL selector,
                                                 id provider, id overlay) {
    YTKACEForwardProductOverlay(receiver, selector, provider, overlay,
                                 OriginalDidUpdatePlayerOverlayContent);
}

static BOOL YTKACEHasProductsInVideoOverlay(id receiver, SEL selector) {
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.ProductsHidden")) return NO;
    return OriginalHasProductsInVideoOverlay != NULL &&
        ((BOOL (*)(id, SEL))OriginalHasProductsInVideoOverlay)(receiver, selector);
}

static id YTKACEProductsInVideoOverlay(id receiver, SEL selector) {
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.ProductsHidden")) return nil;
    return OriginalProductsInVideoOverlay == NULL ? nil :
        ((id (*)(id, SEL))OriginalProductsInVideoOverlay)(receiver, selector);
}

static void YTKACETimelyShelfDidInsert(id receiver, SEL selector,
                                         id provider, id overlay) {
    YTKACEForwardProductOverlay(receiver, selector, provider, overlay,
                                 OriginalTimelyShelfDidInsert);
}

static void YTKACETimelyShelfDidUpdate(id receiver, SEL selector,
                                        id provider, id overlay) {
    YTKACEForwardProductOverlay(receiver, selector, provider, overlay,
                                 OriginalTimelyShelfDidUpdate);
}

static void YTKACEUpdateTimelyShelfOverlay(id receiver, SEL selector,
                                            id overlay) {
    if (YTKACEShouldDropProductOverlay(overlay)) {
        return;
    }
    if (OriginalUpdateTimelyShelfOverlay != NULL) {
        ((void (*)(id, SEL, id))OriginalUpdateTimelyShelfOverlay)(
            receiver, selector, overlay);
    }
}

static BOOL YTKACETimelyShelfOverlayIsProduct(id overlay) {
    if (overlay == nil) return NO;
    id renderer = YTKACETimelyShelfElementsRenderer(overlay);
    if (renderer == nil) return YTKACEProductOverlayMatches(overlay);
    NSNumber *cached =
        objc_getAssociatedObject(renderer, YTKACETimelyShelfProductAssociation);
    if (cached == nil) {
        cached = @(YTKACEProductOverlayMatches(overlay));
        objc_setAssociatedObject(renderer, YTKACETimelyShelfProductAssociation,
                                 cached, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return cached.boolValue;
}

static BOOL YTKACETimelyShelfShowsProduct(id manager) {
    if (manager == nil) return NO;
    id active =
        YTKACEProductOverlayModelValue(manager, @"activeTimelyShelfOverlay");
    if (active != nil) return YTKACETimelyShelfOverlayIsProduct(active);
    if (YTKACEProductOverlayBoolValue(manager,
                                      @"isIosMultipleTimelyShelvesEnabled")) {
        return NO;
    }
    NSDictionary *shelves =
        YTKACEProductOverlayModelValue(manager, @"timelyShelfDictionary");
    if (![shelves isKindOfClass:NSDictionary.class]) return NO;
    for (id overlay in shelves.allValues) {
        if (YTKACETimelyShelfOverlayIsProduct(overlay)) return YES;
    }
    return NO;
}

static id YTKACETimelyShelfManagerForOwner(id owner) {
    SEL managerSelector = NSSelectorFromString(@"timelyShelfStateManager");
    if (![owner respondsToSelector:managerSelector] &&
        [owner respondsToSelector:@selector(delegate)]) {
        owner = ((id (*)(id, SEL))objc_msgSend)(owner, @selector(delegate));
    }
    if (![owner respondsToSelector:managerSelector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(owner, managerSelector);
}

static void YTKACEUpdateTimelyShelfStateWith(id receiver, SEL selector,
                                              NSInteger state) {
    if (state != YTKACETimelyShelfStateHidden &&
        YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.ProductsHidden") &&
        YTKACETimelyShelfShowsProduct(receiver)) {
        state = YTKACETimelyShelfStateHidden;
    }
    if (OriginalUpdateTimelyShelfStateWith != NULL) {
        ((void (*)(id, SEL, NSInteger))OriginalUpdateTimelyShelfStateWith)(
            receiver, selector, state);
    }
}

static void YTKACETimelyShelfFrame(id receiver, SEL selector,
                                    id shelf, CGRect overlayBounds) {
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.ProductsHidden") &&
        YTKACETimelyShelfOverlayIsProduct(shelf)) {
        id view = YTKACEProductOverlayModelValue(shelf, @"overlayView");
        if ([view isKindOfClass:UIView.class]) {
            UIView *shelfView = (UIView *)view;
            YTKACEProductHiddenCounted(shelfView, YES);
            YTKACEProductSetHidden(shelfView, YES);
            shelfView.frame = CGRectZero;
        }
        return;
    }
    if (OriginalTimelyShelfFrame != NULL) {
        ((void (*)(id, SEL, id, CGRect))OriginalTimelyShelfFrame)(
            receiver, selector, shelf, overlayBounds);
    }
}

static CGFloat YTKACETimelyShelfHeightHook(id receiver, SEL selector) {
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.ProductsHidden") &&
        YTKACETimelyShelfShowsProduct(
            YTKACETimelyShelfManagerForOwner(receiver))) {
        return 0.0;
    }
    static Class barClass;
    static Class inputClass;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        barClass = NSClassFromString(@"YTPlayerBarController");
        inputClass = NSClassFromString(@"YTPlayerBarLayoutInput");
    });
    IMP original = OriginalTimelyShelfHeightVC;
    if (barClass != Nil && [receiver isKindOfClass:barClass]) {
        original = OriginalTimelyShelfHeightBar;
    } else if (inputClass != Nil && [receiver isKindOfClass:inputClass]) {
        original = OriginalTimelyShelfHeightInput;
    }
    return original == NULL ? 0.0 :
        ((CGFloat (*)(id, SEL))original)(receiver, selector);
}

static BOOL YTKACEShouldHidePreviousButton(id receiver, SEL selector) {
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.PreviousNextHidden")) return YES;
    // seeking works without a previous video
    if (YTKACEPreviousNextSeekSeconds() > 0) return NO;
    return OriginalShouldHidePreviousButton == NULL
        ? NO
        : ((BOOL (*)(id, SEL))OriginalShouldHidePreviousButton)(
            receiver, selector);
}

static BOOL YTKACEShouldHideNextButton(id receiver, SEL selector) {
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.PreviousNextHidden")) return YES;
    if (YTKACEPreviousNextSeekSeconds() > 0) return NO;
    return OriginalShouldHideNextButton == NULL
        ? NO
        : ((BOOL (*)(id, SEL))OriginalShouldHideNextButton)(
            receiver, selector);
}

static void YTKACESetPreviousButtonEnabled(id receiver, SEL selector, BOOL enabled) {
    ((void (*)(id, SEL, BOOL))OriginalSetPreviousButtonEnabled)(
        receiver, selector, enabled || YTKACEPreviousNextSeekSeconds() > 0);
    YTKACEApplyPreviousNextVisibility(
        receiver,
        YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.PreviousNextHidden"));
}

static void YTKACESetNextButtonEnabled(id receiver, SEL selector, BOOL enabled) {
    ((void (*)(id, SEL, BOOL))OriginalSetNextButtonEnabled)(
        receiver, selector, enabled || YTKACEPreviousNextSeekSeconds() > 0);
    YTKACEApplyPreviousNextVisibility(
        receiver,
        YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.PreviousNextHidden"));
}

static BOOL YTKACEPlayerBarShouldShow(id receiver, SEL selector, id controller) {
    if (YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.ProgressAlwaysVisible")) {
        return YES;
    }
    return ((BOOL (*)(id, SEL, id))OriginalPlayerBarShouldShow)(receiver, selector, controller);
}

static BOOL YTKACEAutonavFlag(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] && ((BOOL (*)(id, SEL))objc_msgSend)(object, selector);
}

static void YTKACEAutonavShowEndscreen(id receiver, SEL selector) {
    if (!YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.AutoplayPromptHidden")) {
        if (OriginalAutonavShowEndscreen != NULL) {
            ((void (*)(id, SEL))OriginalAutonavShowEndscreen)(receiver, selector);
        }
        return;
    }
    SEL delegateGetter = NSSelectorFromString(@"endscreenDelegate");
    id delegate = [receiver respondsToSelector:delegateGetter] ?
        ((id (*)(id, SEL))objc_msgSend)(receiver, delegateGetter) : nil;
    SEL play = NSSelectorFromString(@"playAutonav");
    if ((YTKACEAutonavFlag(receiver, @"shouldAutonavInBackground") ||
         YTKACEAutonavFlag(receiver, @"shouldStartCountdown")) &&
        !YTKACEAutonavFlag(delegate, @"isVideoInSingleLoop") &&
        [receiver respondsToSelector:play]) {
        ((void (*)(id, SEL))objc_msgSend)(receiver, play);
    }
}

static void YTKACEApplyWatermarkNode(id node) {
    BOOL hide = YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.WatermarkHidden");
    if (!hide && objc_getAssociatedObject(node, YTKACEWatermarkNodeAssociation) == nil) return;
    objc_setAssociatedObject(node, YTKACEWatermarkNodeAssociation, hide ? @YES : nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ((void (*)(id, SEL, BOOL))objc_msgSend)(node, NSSelectorFromString(@"setHidden:"), hide);
}

static void YTKACEWatermarkNodeApply(id receiver, SEL selector) {
    if (OriginalWatermarkNodeApply != NULL) {
        ((void (*)(id, SEL))OriginalWatermarkNodeApply)(receiver, selector);
    }
    SEL getter = NSSelectorFromString(@"accessibilityIdentifier");
    if (![receiver respondsToSelector:getter] ||
        ![receiver respondsToSelector:NSSelectorFromString(@"setHidden:")]) {
        return;
    }
    id identifier = ((id (*)(id, SEL))objc_msgSend)(receiver, getter);
    if (![identifier isKindOfClass:NSString.class] || ![identifier isEqualToString:@"watermark_image"]) return;
    if (NSThread.isMainThread) {
        YTKACEApplyWatermarkNode(receiver);
        return;
    }
    __weak id weakNode = receiver;
    dispatch_async(dispatch_get_main_queue(), ^{
        id node = weakNode;
        if (node != nil) YTKACEApplyWatermarkNode(node);
    });
}

static NSString *const YTKACEFullscreenActionsKey =
    @"YTKACE.Preference.Overlay.FullscreenActionsHidden";

static CGFloat const YTKACEFullscreenActionsReservedHeight = 34.0;

static IMP OriginalFullscreenActionsLayout;
static IMP OriginalFullscreenEngagementLayout;
static IMP OriginalFullscreenActionBarHeight;
static IMP OriginalFullscreenActionsSizeThatFits;
static void YTKACEApplyHidden(UIView *view, NSString *key) {
    const BOOL hidden = YTKACEFeatureEnabled(key);
    if (view.hidden != hidden) view.hidden = hidden;
}

// Fullscreen bar (under the progress bar): a pill of buttons on the left and
// More videos on the right, both built from Elements nodes. Hidden buttons are
// collapsed to zero width so the pill shrinks to the ones left.
typedef struct { NSInteger unit; CGFloat value; } YTKACEDimension;
static const void *YTKACEFullscreenCollapsedKey = &YTKACEFullscreenCollapsedKey;
static const void *YTKACEFullscreenWidthsKey = &YTKACEFullscreenWidthsKey;

static id YTKACEFullscreenGet(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return object != nil && [object respondsToSelector:selector]
        ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

static void YTKACEFullscreenRelayout(id node) {
    for (id current = node; current != nil; current = YTKACEFullscreenGet(current, @"supernode")) {
        SEL invalidate = NSSelectorFromString(@"invalidateCalculatedLayout");
        if ([current respondsToSelector:invalidate]) ((void (*)(id, SEL))objc_msgSend)(current, invalidate);
        SEL needs = NSSelectorFromString(@"setNeedsLayout");
        if ([current respondsToSelector:needs]) ((void (*)(id, SEL))objc_msgSend)(current, needs);
    }
}

static BOOL YTKACEFullscreenCollapse(id node, BOOL collapse) {
    if (node == nil) return NO;
    if ([objc_getAssociatedObject(node, YTKACEFullscreenCollapsedKey) boolValue] == collapse) return NO;
    id style = YTKACEFullscreenGet(node, @"style");
    NSArray<NSString *> *names = @[@"width", @"minWidth", @"maxWidth"];
    if (collapse) {
        NSMutableArray *saved = [NSMutableArray array];
        for (NSString *name in names) {
            SEL getter = NSSelectorFromString(name);
            YTKACEDimension value = {0, 0};
            if ([style respondsToSelector:getter]) {
                value = ((YTKACEDimension (*)(id, SEL))objc_msgSend)(style, getter);
            }
            [saved addObject:[NSValue valueWithBytes:&value objCType:@encode(YTKACEDimension)]];
        }
        objc_setAssociatedObject(node, YTKACEFullscreenWidthsKey, saved, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    NSArray<NSValue *> *saved = objc_getAssociatedObject(node, YTKACEFullscreenWidthsKey);
    for (NSUInteger index = 0; index < names.count; index++) {
        NSString *name = names[index];
        SEL setter = NSSelectorFromString([NSString stringWithFormat:@"set%@%@:",
            [name substringToIndex:1].uppercaseString, [name substringFromIndex:1]]);
        if (![style respondsToSelector:setter]) continue;
        YTKACEDimension value = {1, 0};
        if (!collapse) {
            value = (YTKACEDimension){0, 0};
            if (index < saved.count) [saved[index] getValue:&value];
        }
        ((void (*)(id, SEL, YTKACEDimension))objc_msgSend)(style, setter, value);
    }
    SEL hidden = NSSelectorFromString(@"setHidden:");
    if ([node respondsToSelector:hidden]) ((void (*)(id, SEL, BOOL))objc_msgSend)(node, hidden, collapse);
    objc_setAssociatedObject(node, YTKACEFullscreenCollapsedKey, @(collapse), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return YES;
}

static NSString *YTKACEFullscreenID(id node) {
    id value = YTKACEFullscreenGet(node, @"accessibilityIdentifier");
    return [value isKindOfClass:NSString.class] ? value : @"";
}

static NSArray *YTKACEFullscreenChildren(id node) {
    NSArray *children = YTKACEFullscreenGet(node, @"yogaChildren");
    return [children isKindOfClass:NSArray.class] ? children : @[];
}

// The bar's nodes:
//   root > wrapper > [pill, spacer, More videos]
//   pill > [glass, wrapper > like, wrapper > dislike, ..., wrapper > ⋯]
// Wrappers have no size of their own; each button is the one node inside.
static id YTKACEFullscreenButton(id slot) {
    if (YTKACEFullscreenID(slot).length != 0) return slot;
    for (id child in YTKACEFullscreenChildren(slot)) {
        if (YTKACEFullscreenID(child).length != 0) return child;
    }
    return nil;
}

static BOOL YTKACEFullscreenIsPill(id group) {
    for (id slot in YTKACEFullscreenChildren(group)) {
        if ([YTKACEFullscreenID(YTKACEFullscreenButton(slot)) isEqualToString:@"id.video.like.button"]) return YES;
    }
    return NO;
}

// Some bars have no Like button (iPad, some videos: just ⋯ and chat). Then the pill is the
// first group holding any of YouTube's bar buttons.
static BOOL YTKACEFullscreenHasBarButton(id group) {
    static NSSet<NSString *> *ids;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ids = [NSSet setWithArray:@[@"id.video.like.button", @"id.video.dislike.button", @"id.video.add_to.button",
                                    @"id.video.share.button", @"id.player.chat.toggle.button", @"id.elements.button"]];
    });
    for (id slot in YTKACEFullscreenChildren(group)) {
        NSString *identifier = YTKACEFullscreenID(YTKACEFullscreenButton(slot));
        if (identifier != nil && [ids containsObject:identifier]) return YES;
    }
    return NO;
}

static const void *YTKACEFullscreenNameKey = &YTKACEFullscreenNameKey;

// YTKACE's buttons in the fullscreen zone, as [{id, width}] in their own
// order. Each gets a gap of that width in YouTube's pill, placed by the saved
// order (which names YouTube's buttons and ours), and OverlayButtonHost lays
// the button over it. The gap is a margin on the YouTube button next to it.
// Extra nodes in the pill never become real subnodes, and Texture crashes
// when it later inserts a button at a position counted with them.
NSArray<NSDictionary *> *YTKACEFullscreenGroups = nil;

typedef struct {
    YTKACEDimension top, left, bottom, right, start, end, horizontal, vertical, all;
} YTKACEEdgeInsets;

static const void *YTKACEFullscreenMarginKey = &YTKACEFullscreenMarginKey;
static const void *YTKACEFullscreenGapKey = &YTKACEFullscreenGapKey;
static __weak id YTKACEFullscreenLivePill;
// group id -> {slot, offset, width, gap, after}
static NSDictionary<NSString *, NSDictionary *> *YTKACEFullscreenAnchors;

// Finds element's spot in a layout tree, relative to the tree's node.
static BOOL YTKACEFindInLayout(id layout, id element, CGPoint origin, int depth, CGRect *frame) {
    if (layout == nil || depth > 6) return NO;
    for (id sublayout in YTKACEFullscreenGet(layout, @"sublayouts")) {
        CGPoint position = ((CGPoint (*)(id, SEL))objc_msgSend)(sublayout, NSSelectorFromString(@"position"));
        CGSize size = ((CGSize (*)(id, SEL))objc_msgSend)(sublayout, NSSelectorFromString(@"size"));
        CGPoint at = CGPointMake(origin.x + (isfinite(position.x) ? position.x : 0.0),
                                 origin.y + (isfinite(position.y) ? position.y : 0.0));
        if (YTKACEFullscreenGet(sublayout, @"layoutElement") == element) {
            *frame = (CGRect){at, size};
            return YES;
        }
        if (YTKACEFindInLayout(sublayout, element, at, depth + 1, frame)) return YES;
    }
    return NO;
}

// Where the gap for one of our buttons is, in view's coordinates. It comes
// from the spot of the YouTube button it sits beside in the pill's last layout.
// YES when YouTube's fullscreen pill is mirrored (right-to-left languages): our groups then go
// into it in the opposite order, so each still sits in its own gap.
static BOOL YTKACEFullscreenRTL;
// YouTube's ⋯ in the fullscreen bar (a Texture node): only its menu gets YTKACE's ⋯ rows.
static __weak id YTKACEFullscreenOverflowButton;
BOOL YTKACEIsFullscreenOverflowSource(UIView *view) {
    id button = YTKACEFullscreenOverflowButton;
    SEL loaded = NSSelectorFromString(@"isNodeLoaded");
    if (button == nil || view == nil || ![button respondsToSelector:loaded] ||
        !((BOOL (*)(id, SEL))objc_msgSend)(button, loaded)) return NO;
    UIView *own = YTKACEFullscreenGet(button, @"view");
    if (![own isKindOfClass:UIView.class]) return NO;
    return view == own || [view isDescendantOfView:own];
}
BOOL YTKACEFullscreenPillMirrored(void) { return YTKACEFullscreenRTL; }

BOOL YTKACEFullscreenGroupFrame(NSString *group, UIView *view, CGRect *frame) {
    NSDictionary *anchor = YTKACEFullscreenAnchors[group];
    id pill = YTKACEFullscreenLivePill;
    id slot = anchor[@"slot"];
    if (slot == nil || pill == nil || view == nil) return NO;
    SEL loaded = NSSelectorFromString(@"isNodeLoaded");
    if (![pill respondsToSelector:loaded] || !((BOOL (*)(id, SEL))objc_msgSend)(pill, loaded)) return NO;
    CALayer *layer = YTKACEFullscreenGet(pill, @"layer");
    if (![layer isKindOfClass:CALayer.class]) return NO;
    BOOL inside = NO;
    for (CALayer *current = layer; current != nil; current = current.superlayer) {
        if (current == view.layer) { inside = YES; break; }
    }
    id layout = YTKACEFullscreenGet(pill, @"calculatedLayout");
    CGRect local;
    if (!inside || !YTKACEFindInLayout(layout, slot, CGPointZero, 0, &local)) return NO;
    const CGFloat width = [anchor[@"width"] doubleValue];
    const CGFloat offset = [anchor[@"offset"] doubleValue];
    if (width < 1.0) return NO;
    const BOOL after = [anchor[@"after"] boolValue];
    const CGFloat gap = [anchor[@"gap"] doubleValue];
    // A mirrored pill (right-to-left languages) runs from the right: the room before a button is
    // on its right, the room after the last one on its left.
    const CGFloat x = [anchor[@"rtl"] boolValue]
        ? (after ? CGRectGetMinX(local) - offset - width : CGRectGetMaxX(local) + gap - offset - width)
        : (after ? CGRectGetMaxX(local) + offset : CGRectGetMinX(local) - gap + offset);
    CGFloat midY = CGRectGetMidY(local);
    if (CGRectGetHeight(local) < 1.0 && layout != nil) {
        midY = ((CGSize (*)(id, SEL))objc_msgSend)(layout, NSSelectorFromString(@"size")).height / 2.0;
    }
    *frame = [layer convertRect:CGRectMake(x, midY - 24.0, width, 48.0) toLayer:view.layer];
    return YES;
}

// Adds our gap to the margin YouTube gave the button. Yoga uses start/end
// over left/right when they're set. Returns YES when it changed.
static BOOL YTKACESetSlotGap(id slot, CGFloat before, CGFloat after, BOOL rtl) {
    NSArray *applied = objc_getAssociatedObject(slot, YTKACEFullscreenGapKey);
    NSArray *wanted = @[@(before), @(after), @(rtl && (before > 0.0 || after > 0.0))];
    if ([applied ?: @[@0.0, @0.0, @NO] isEqualToArray:wanted]) return NO;
    id style = YTKACEFullscreenGet(slot, @"style");
    SEL getter = NSSelectorFromString(@"margin");
    SEL setter = NSSelectorFromString(@"setMargin:");
    if (![style respondsToSelector:getter] || ![style respondsToSelector:setter]) return NO;
    YTKACEEdgeInsets margin;
    NSValue *saved = objc_getAssociatedObject(slot, YTKACEFullscreenMarginKey);
    if (saved == nil) {
        margin = ((YTKACEEdgeInsets (*)(id, SEL))objc_msgSend)(style, getter);
        objc_setAssociatedObject(slot, YTKACEFullscreenMarginKey,
                                 [NSValue valueWithBytes:&margin objCType:@encode(YTKACEEdgeInsets)],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else {
        [saved getValue:&margin];
    }
    // Before and after in the pill's order: on a mirrored pill, without start/end, that's right and left.
    YTKACEDimension *leading = margin.start.unit != 0 ? &margin.start : (rtl ? &margin.right : &margin.left);
    YTKACEDimension *trailing = margin.end.unit != 0 ? &margin.end : (rtl ? &margin.left : &margin.right);
    if (before > 0.0) *leading = (YTKACEDimension){1, (leading->unit == 1 ? leading->value : 0.0) + before};
    if (after > 0.0) *trailing = (YTKACEDimension){1, (trailing->unit == 1 ? trailing->value : 0.0) + after};
    ((void (*)(id, SEL, YTKACEEdgeInsets))objc_msgSend)(style, setter, margin);
    objc_setAssociatedObject(slot, YTKACEFullscreenGapKey, wanted, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return YES;
}

// Puts YouTube's buttons in the saved order and gives ours their gaps. Buttons
// the order doesn't name keep their place after the named ones; ours not named
// go last. The reorder is done after the current layout pass. Returns YES when
// a gap changed.
static BOOL YTKACEOrderFullscreenPill(id pill, NSArray *slots, NSArray<NSString *> *keys) {
    NSArray *children = YTKACEFullscreenChildren(pill);
    NSArray *order = YTKACEPreferenceObject(@"YTKACE.Preference.Fullscreen.Order");
    if (![order isKindOfClass:NSArray.class]) order = @[];
    NSMutableDictionary<NSString *, NSNumber *> *widths = [NSMutableDictionary dictionary];
    for (NSDictionary *group in YTKACEFullscreenGroups) {
        NSString *identifier = group[@"id"];
        if (identifier.length != 0 && [group[@"width"] doubleValue] > 0.0) widths[identifier] = group[@"width"];
    }
    NSMutableArray *sequence = [NSMutableArray array];
    for (id name in order) {
        if (![name isKindOfClass:NSString.class]) continue;
        id item = widths[name] != nil ? name : nil;
        if (item == nil && slots.count == keys.count) {
            NSUInteger index = [keys indexOfObject:name];
            if (index != NSNotFound) item = slots[index];
        }
        if (item != nil && ![sequence containsObject:item]) [sequence addObject:item];
    }
    // YouTube buttons the saved order doesn't name (e.g. live chat replay) go just before ⋯,
    // which YouTube always keeps last, instead of after it.
    NSUInteger overflowIndex = slots.count == keys.count ? [keys indexOfObject:@"Overflow"] : NSNotFound;
    id overflowSlot = overflowIndex != NSNotFound ? slots[overflowIndex] : nil;
    for (id slot in slots) {
        if ([sequence containsObject:slot]) continue;
        NSUInteger at = overflowSlot != nil ? [sequence indexOfObject:overflowSlot] : NSNotFound;
        if (at != NSNotFound) [sequence insertObject:slot atIndex:at];
        else [sequence addObject:slot];
    }
    for (NSDictionary *group in YTKACEFullscreenGroups) {
        NSString *identifier = group[@"id"];
        if (widths[identifier] != nil && ![sequence containsObject:identifier]) [sequence addObject:identifier];
    }
    // Our groups run up to the next YouTube button, or after the last one.
    NSMutableDictionary<NSString *, NSDictionary *> *anchors = [NSMutableDictionary dictionary];
    NSMapTable *before = [NSMapTable strongToStrongObjectsMapTable];
    NSMutableArray *sorted = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *pending = [NSMutableArray array];
    CGFloat run = 0.0;
    for (id item in sequence) {
        if ([item isKindOfClass:NSString.class]) {
            [pending addObject:@{@"id": item, @"offset": @(run)}];
            run += widths[item].doubleValue;
            continue;
        }
        for (NSDictionary *entry in pending) {
            anchors[entry[@"id"]] = @{@"slot": item, @"offset": entry[@"offset"], @"width": widths[entry[@"id"]],
                                      @"gap": @(run), @"after": @NO};
        }
        if (run > 0.0) [before setObject:@(run) forKey:item];
        [pending removeAllObjects];
        run = 0.0;
        [sorted addObject:item];
    }
    id last = sorted.lastObject;
    if (last != nil) {
        for (NSDictionary *entry in pending) {
            anchors[entry[@"id"]] = @{@"slot": last, @"offset": entry[@"offset"], @"width": widths[entry[@"id"]],
                                      @"gap": @(run), @"after": @YES};
        }
    }
    // A mirrored pill (right-to-left languages): its buttons run from the right in YouTube's last
    // layout, so our gaps and buttons go the other way too.
    BOOL rtl = UIApplication.sharedApplication.userInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    CGRect firstFrame, lastFrame;
    id layout = YTKACEFullscreenGet(pill, @"calculatedLayout");
    if (sorted.count >= 2 && YTKACEFindInLayout(layout, sorted.firstObject, CGPointZero, 0, &firstFrame) &&
        YTKACEFindInLayout(layout, sorted.lastObject, CGPointZero, 0, &lastFrame) &&
        fabs(CGRectGetMidX(firstFrame) - CGRectGetMidX(lastFrame)) > 1.0) {
        rtl = CGRectGetMidX(firstFrame) > CGRectGetMidX(lastFrame);
    }
    YTKACEFullscreenRTL = rtl;
    for (NSString *group in anchors.allKeys) {
        NSMutableDictionary *entry = [anchors[group] mutableCopy];
        entry[@"rtl"] = @(rtl);
        anchors[group] = entry;
    }
    BOOL changed = NO;
    for (id slot in slots) {
        changed |= YTKACESetSlotGap(slot, [[before objectForKey:slot] doubleValue],
                                    slot == last && pending.count != 0 ? run : 0.0, rtl);
    }
    YTKACEFullscreenAnchors = anchors;

    // Everything else (the glass) keeps its side of the buttons.
    NSMutableArray *leading = [NSMutableArray array];
    NSMutableArray *trailing = [NSMutableArray array];
    BOOL seen = NO;
    for (id child in children) {
        if ([slots containsObject:child]) seen = YES;
        else [seen ? trailing : leading addObject:child];
    }
    NSMutableArray *next = [leading mutableCopy];
    [next addObjectsFromArray:sorted];
    [next addObjectsFromArray:trailing];
    if ([next isEqualToArray:children]) return changed;
    __weak id weakPill = pill;
    dispatch_async(dispatch_get_main_queue(), ^{
        id strongPill = weakPill;
        if (![YTKACEFullscreenChildren(strongPill) isEqualToArray:children]) return;
        SEL set = NSSelectorFromString(@"setYogaChildren:");
        if (![strongPill respondsToSelector:set]) return;
        @try {
            ((void (*)(id, SEL, id))objc_msgSend)(strongPill, set, next);
        } @catch (NSException *exception) {
            YTKACEDebugLog(@"fsbar", @"reorder threw %@", exception.reason);
            return;
        }
        YTKACEFullscreenRelayout(strongPill);
    });
    return changed;
}

static void YTKACEApplyFullscreenBar(UIView *bar) {
    id root = nil;
    for (UIView *subview in bar.subviews) {
        root = YTKACEFullscreenGet(subview, @"keepalive_node");
        if (root != nil) break;
    }
    // Step through single-child wrappers to the row of groups.
    NSArray *groups = YTKACEFullscreenChildren(root);
    for (NSUInteger step = 0; groups.count == 1 && step < 3; step++) {
        groups = YTKACEFullscreenChildren(groups.firstObject);
    }
    id pill = nil;
    for (id group in groups) {
        if (YTKACEFullscreenIsPill(group)) pill = group;
    }
    for (id group in groups) {
        if (pill != nil) break;
        if (YTKACEFullscreenHasBarButton(group)) pill = group;
    }
    if (pill == nil) return;
    BOOL changed = NO;
    BOOL hideMore = YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.MoreVideosHidden");
    for (id group in groups) {
        if (group == pill || YTKACEFullscreenChildren(group).count == 0) continue;
        changed |= YTKACEFullscreenCollapse(group, hideMore);
    }
    NSMutableArray *buttons = [NSMutableArray array];
    NSMutableArray *slots = [NSMutableArray array];
    for (id slot in YTKACEFullscreenChildren(pill)) {
        id button = YTKACEFullscreenButton(slot);
        if (button == nil) continue;
        [buttons addObject:button];
        [slots addObject:slot];
    }
    // Comments, Ask and ⋯ share an id; in YouTube's order Comments follows
    // dislike and ⋯ is last. Each button is named the first time it's seen,
    // before any reordering, and keeps that name.
    NSUInteger last = NSNotFound;
    for (NSUInteger index = 0; index < buttons.count; index++) {
        if ([YTKACEFullscreenID(buttons[index]) isEqualToString:@"id.elements.button"]) last = index;
    }
    // When the response's bar was read, the shared-id buttons are named in
    // the order it listed them; that also works when Dislike isn't there.
    NSMutableArray<NSString *> *elementNames = [NSMutableArray array];
    for (NSString *name in YTKACEFullscreenBarNames() ?: @[]) {
        if (![@[@"Like", @"Dislike", @"Save", @"Share", @"LiveChat"] containsObject:name]) {
            [elementNames addObject:[name isEqualToString:@"?"] ? @"" : name];
        }
    }
    NSUInteger elementCount = 0;
    for (id button in buttons) {
        if ([YTKACEFullscreenID(button) isEqualToString:@"id.elements.button"]) elementCount++;
    }
    if (elementNames.count != elementCount) [elementNames removeAllObjects];
    NSUInteger elementIndex = 0;
    BOOL afterDislike = NO;
    NSUInteger shown = 0;
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    for (NSUInteger index = 0; index < buttons.count; index++) {
        id button = buttons[index];
        NSString *identifier = YTKACEFullscreenID(button);
        NSString *key = objc_getAssociatedObject(button, YTKACEFullscreenNameKey);
        if (key == nil) {
            if ([identifier isEqualToString:@"id.video.like.button"]) key = @"Like";
            else if ([identifier isEqualToString:@"id.video.dislike.button"]) key = @"Dislike";
            else if ([identifier isEqualToString:@"id.video.add_to.button"]) key = @"Save";
            else if ([identifier isEqualToString:@"id.video.share.button"]) key = @"Share";
            else if ([identifier isEqualToString:@"id.player.chat.toggle.button"]) key = @"LiveChat";
            else if ([identifier isEqualToString:@"id.elements.button"]) {
                key = elementIndex < elementNames.count ? elementNames[elementIndex]
                    : (afterDislike ? @"Comments" : (index == last ? @"Overflow" : @"Ask"));
            }
            if (key != nil) objc_setAssociatedObject(button, YTKACEFullscreenNameKey, key, OBJC_ASSOCIATION_COPY_NONATOMIC);
        }
        if ([identifier isEqualToString:@"id.elements.button"]) elementIndex++;
        if ([key isEqualToString:@"Overflow"]) YTKACEFullscreenOverflowButton = button;
        [keys addObject:key ?: @""];
        afterDislike = [identifier isEqualToString:@"id.video.dislike.button"];
        BOOL hide = key != nil && YTKACEFeatureEnabled(
            [NSString stringWithFormat:@"YTKACE.Preference.Fullscreen.%@Hidden", key]);
        changed |= YTKACEFullscreenCollapse(button, hide);
        if (slots[index] != button) changed |= YTKACEFullscreenCollapse(slots[index], hide);
        if (!hide) shown++;
    }
    // Nothing left in the pill: hide its glass too, unless YTKACE's buttons use it.
    changed |= YTKACEFullscreenCollapse(pill, buttons.count != 0 && shown == 0 && YTKACEFullscreenGroups.count == 0);
    YTKACEFullscreenLivePill = pill;
    changed |= YTKACEOrderFullscreenPill(pill, slots, keys);
    if (changed) YTKACEFullscreenRelayout(root);
}

// Fullscreen's More videos cards wait below the screen until you swipe them up. For some
// accounts YouTube rests them a little higher, so their top peeks over the fullscreen button
// bar and covers its buttons. A peek of up to 40pt is pushed down below the bar; the push
// eases off over the next 40pt of a swipe, and cards pulled up further aren't touched.
// Only the contents move (sublayerTransform): YouTube's swipe reads the cards view's frame.
static __weak UIView *YTKACELiveFullscreenBar;
static IMP OriginalRelatedVideosLayout;
static const CGFloat YTKACECardsPeekLimit = 40.0;

static void YTKACEKeepCardsBelowBar(UIView *related) {
    UIView *cards = related.subviews.firstObject;
    UIWindow *window = related.window;
    if (cards == nil || window == nil) return;
    UIView *bar = YTKACELiveFullscreenBar;
    CGFloat push = 0.0;
    if (bar.window == window && !bar.hidden) {
        // The cards' place as YouTube set it, without our push.
        CGRect laid = CGRectMake(cards.center.x - cards.bounds.size.width * 0.5,
                                 cards.center.y - cards.bounds.size.height * 0.5,
                                 cards.bounds.size.width, cards.bounds.size.height);
        CGFloat top = CGRectGetMinY([cards.superview convertRect:laid toView:nil]);
        CGFloat barBottom = MIN(CGRectGetMaxY([bar convertRect:bar.bounds toView:nil]), CGRectGetHeight(window.bounds));
        // Covering the bar by up to the limit: pushed fully; up to twice that: easing off.
        push = MAX(0.0, MIN(YTKACECardsPeekLimit, top - (barBottom - 2.0 * YTKACECardsPeekLimit)));
        if (top >= barBottom) push = 0.0;
    }
    CATransform3D shift = push > 0.0 ? CATransform3DMakeTranslation(0.0, push, 0.0) : CATransform3DIdentity;
    if (CATransform3DEqualToTransform(cards.layer.sublayerTransform, shift)) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    cards.layer.sublayerTransform = shift;
    [CATransaction commit];
}

static void YTKACERelatedVideosLayout(UIView *receiver, SEL selector) {
    ((void (*)(id, SEL))OriginalRelatedVideosLayout)(receiver, selector);
    YTKACEKeepCardsBelowBar(receiver);
}

static void YTKACEFullscreenActionsLayout(UIView *receiver, SEL selector) {
    if (OriginalFullscreenActionsLayout != NULL) {
        ((void (*)(id, SEL))OriginalFullscreenActionsLayout)(receiver, selector);
    }
    YTKACEApplyHidden(receiver, YTKACEFullscreenActionsKey);
    YTKACELiveFullscreenBar = receiver;
    if (!receiver.hidden) {
        YTKACEApplyFullscreenBar(receiver);
        YTKACEFullscreenBarDidLayout(receiver);
    }
}

static void YTKACEFullscreenEngagementLayout(UIView *receiver, SEL selector) {
    if (OriginalFullscreenEngagementLayout != NULL) {
        ((void (*)(id, SEL))OriginalFullscreenEngagementLayout)(receiver, selector);
    }
    YTKACEApplyHidden(receiver, YTKACEFullscreenActionsKey);
}

static CGFloat YTKACEFullscreenActionBarHeight(id receiver, SEL selector) {
    if (YTKACEFeatureEnabled(YTKACEFullscreenActionsKey)) return 0.0;
    return ((CGFloat (*)(id, SEL))OriginalFullscreenActionBarHeight)(
        receiver, selector);
}

static CGSize YTKACEFullscreenActionsSizeThatFits(id receiver, SEL selector,
                                                   CGSize size) {
    CGSize fitted = ((CGSize (*)(id, SEL, CGSize))
        OriginalFullscreenActionsSizeThatFits)(receiver, selector, size);
    if (!YTKACEFeatureEnabled(YTKACEFullscreenActionsKey)) return fitted;
    return CGSizeMake(fitted.width, YTKACEFullscreenActionsReservedHeight);
}

static IMP OriginalCreatePanelNavigation;

// Products panels ("PAproduct_list") can open on their own when a video
// loads (the landscape and iPad sidebar). With Remove Products on, the
// panel isn't created.
static BOOL YTKACEIsProductsPanelCommand(id command) {
    if (!YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.ProductsHidden")) return NO;
    NSString *text = [command description];
    return [text containsString:@"PAproduct_list"] || [text containsString:@"shopping_panel"];
}

static id YTKACECreatePanelNavigation(id self, SEL _cmd, id command, id parent, id delegate) {
    if (YTKACEIsProductsPanelCommand(command)) {
        YTKACEDebugLog(@"products", @"blocked products panel");
        return nil;
    }
    return ((id (*)(id, SEL, id, id, id))OriginalCreatePanelNavigation)(self, _cmd, command, parent, delegate);
}

void YTKACEInstallOverlayVisibilityHooks(void) {
    YTKACEInstallInstanceHook(@"YTEngagementPanelViewControllerManager",
                              @"createNavigationControllerWithRootShowCommand:parentResponder:delegate:",
                              (IMP)YTKACECreatePanelNavigation, &OriginalCreatePanelNavigation);
    YTKACEInstallInstanceHook(@"ELMTextNode", @"__setNodeController:",
                              (IMP)YTKACETextNodeSetNodeController,
                              &OriginalTextNodeSetNodeController);
    YTKACEInstallInstanceHook(@"YTFullscreenActionsView", @"layoutSubviews",
                              (IMP)YTKACEFullscreenActionsLayout,
                              &OriginalFullscreenActionsLayout);
    YTKACEInstallInstanceHook(@"YTRelatedVideosView", @"layoutSubviews",
                              (IMP)YTKACERelatedVideosLayout, &OriginalRelatedVideosLayout);
    YTKACEInstallInstanceHook(@"YTFullscreenEngagementActionBarView",
                              @"layoutSubviews",
                              (IMP)YTKACEFullscreenEngagementLayout,
                              &OriginalFullscreenEngagementLayout);
    YTKACEInstallInstanceHook(@"YTFullscreenEngagementActionBarView",
                              @"actionBarHeight",
                              (IMP)YTKACEFullscreenActionBarHeight,
                              &OriginalFullscreenActionBarHeight);
    YTKACEInstallInstanceHook(@"YTFullscreenActionsView",
                              @"sizeThatFits:",
                              (IMP)YTKACEFullscreenActionsSizeThatFits,
                              &OriginalFullscreenActionsSizeThatFits);
    YTKACERegisterOverlayConfigurator(@"visibility", ^(UIView *overlay,
                                                        UIStackView *stack) {
        for (UIView *subview in overlay.subviews) {
            if (subview != stack) {
                YTKACEApplyOverlayTree(subview);
            }
        }
        YTKACEApplyOverlaySelectors(overlay);
        YTKACEApplyProductVisibility(overlay);
        YTKACEApplyPreviousNextVisibility(
            overlay,
            YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.PreviousNextHidden"));
    });
    YTKACEInstallInstanceHook(@"YTMainAppVideoPlayerOverlayView",
                              @"layoutSubviews",
                              (IMP)YTKACEVideoOverlayLayout,
                              &OriginalVideoOverlayLayout);
    YTKACEInstallInstanceHook(@"YTMainAppVideoPlayerOverlayViewController",
                              @"playerOverlayProvider:didUpdateContentForPlayerOverlay:",
                              (IMP)YTKACEDidUpdatePlayerOverlayContent,
                              &OriginalDidUpdatePlayerOverlayContent);
    YTKACEInstallInstanceHook(@"YTIPlayerOverlayRenderer",
                              @"hasProductsInVideoOverlayRenderer",
                              (IMP)YTKACEHasProductsInVideoOverlay,
                              &OriginalHasProductsInVideoOverlay);
    YTKACEInstallInstanceHook(@"YTIPlayerOverlayRenderer",
                              @"productsInVideoOverlayRenderer",
                              (IMP)YTKACEProductsInVideoOverlay,
                              &OriginalProductsInVideoOverlay);
    YTKACEInstallInstanceHook(@"YTMainAppVideoPlayerOverlayView",
                              @"didAddSubview:",
                              (IMP)YTKACEProductPillDidAddSubviewHook,
                              &OriginalProductPillOverlayDidAddSubview);
    YTKACEInstallInstanceHook(@"YTMainAppControlsOverlayView",
                              @"didAddSubview:",
                              (IMP)YTKACEProductPillDidAddSubviewHook,
                              &OriginalProductPillControlsDidAddSubview);
    YTKACEInstallInstanceHook(@"YTTimelyShelfStateManager",
                              @"playerOverlayProvider:didInsertPlayerOverlay:",
                              (IMP)YTKACETimelyShelfDidInsert,
                              &OriginalTimelyShelfDidInsert);
    YTKACEInstallInstanceHook(@"YTTimelyShelfStateManager",
                              @"playerOverlayProvider:didUpdateContentForPlayerOverlay:",
                              (IMP)YTKACETimelyShelfDidUpdate,
                              &OriginalTimelyShelfDidUpdate);
    YTKACEInstallInstanceHook(@"YTTimelyShelfStateManager",
                              @"updateTimelyShelfOverlay:",
                              (IMP)YTKACEUpdateTimelyShelfOverlay,
                              &OriginalUpdateTimelyShelfOverlay);
    YTKACEInstallInstanceHook(@"YTTimelyShelfStateManager",
                              @"updateTimelyShelfState:",
                              (IMP)YTKACEUpdateTimelyShelfStateWith,
                              &OriginalUpdateTimelyShelfStateWith);
    YTKACEInstallInstanceHook(@"YTMainAppVideoPlayerOverlayView",
                              @"setTimelyShelfFrame:fromOverlayBounds:",
                              (IMP)YTKACETimelyShelfFrame,
                              &OriginalTimelyShelfFrame);
    YTKACEInstallInstanceHook(@"YTMainAppVideoPlayerOverlayViewController",
                              @"timelyShelfHeight",
                              (IMP)YTKACETimelyShelfHeightHook,
                              &OriginalTimelyShelfHeightVC);
    YTKACEInstallInstanceHook(@"YTPlayerBarController",
                              @"timelyShelfHeight",
                              (IMP)YTKACETimelyShelfHeightHook,
                              &OriginalTimelyShelfHeightBar);
    YTKACEInstallInstanceHook(@"YTPlayerBarLayoutInput",
                              @"timelyShelfHeight",
                              (IMP)YTKACETimelyShelfHeightHook,
                              &OriginalTimelyShelfHeightInput);
    YTKACEInstallInstanceHook(@"YTMainAppVideoPlayerOverlayViewController",
                              @"shouldHidePreviousButton",
                              (IMP)YTKACEShouldHidePreviousButton,
                              &OriginalShouldHidePreviousButton);
    YTKACEInstallInstanceHook(@"YTMainAppVideoPlayerOverlayViewController",
                              @"shouldHideNextButton",
                              (IMP)YTKACEShouldHideNextButton,
                              &OriginalShouldHideNextButton);
    YTKACEInstallInstanceHook(@"YTMainAppControlsOverlayView",
                              @"setPreviousButtonEnabled:",
                              (IMP)YTKACESetPreviousButtonEnabled,
                              &OriginalSetPreviousButtonEnabled);
    YTKACEInstallInstanceHook(@"YTMainAppControlsOverlayView",
                              @"setNextButtonEnabled:",
                              (IMP)YTKACESetNextButtonEnabled,
                              &OriginalSetNextButtonEnabled);
    YTKACEInstallInstanceHook(@"YTMainAppVideoPlayerOverlayViewController",
                              @"playerBarControllerShouldShowPlayerBarView:",
                              (IMP)YTKACEPlayerBarShouldShow,
                              &OriginalPlayerBarShouldShow);
    YTKACEInstallInstanceHook(@"YTAutonavEndscreenController",
                              @"showEndscreen",
                              (IMP)YTKACEAutonavShowEndscreen,
                              &OriginalAutonavShowEndscreen);
    YTKACEInstallInstanceHook(@"ELMImageNode",
                              @"controllerDidApplyProperties",
                              (IMP)YTKACEWatermarkNodeApply,
                              &OriginalWatermarkNodeApply);
}
