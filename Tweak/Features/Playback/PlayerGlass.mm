#import "../../YTKACE.h"
#import "../Downloads/DownloadLog.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

static IMP OriginalFrostedLayout;
static IMP OriginalFrostedMoveToWindow;
static const void *YTKACEPlayerGlassAssociation = &YTKACEPlayerGlassAssociation;
static const void *YTKACEPlayerWrapAssociation = &YTKACEPlayerWrapAssociation;
static const void *YTKACEPillPortalsAssociation = &YTKACEPillPortalsAssociation;

static BOOL YTKACEInPlayerControls(UIView *view) {
    NSUInteger depth = 0;
    for (UIView *current = view.superview; current != nil && depth < 10; current = current.superview, depth++) {
        NSString *name = NSStringFromClass(current.class);
        if ([name containsString:@"Overlay"] || [name containsString:@"Player"] ||
            [name containsString:@"Fullscreen"] || [name containsString:@"Watch"]) return YES;
    }
    return NO;
}

static NSArray<UIView *> *YTKACEFrostedLayers(UIView *frosted) {
    NSMutableArray<UIView *> *views = [NSMutableArray array];
    for (NSString *key in @[@"_blurEffectView", @"_overlayView"]) {
        id view = nil;
        @try { view = [frosted valueForKey:key]; } @catch (__unused NSException *exception) {}
        if ([view isKindOfClass:UIView.class]) [views addObject:view];
    }
    return views;
}

static UIVisualEffect *YTKACEPlayerGlassEffect(BOOL interactive) {
    Class effectClass = NSClassFromString(@"UIGlassEffect");
    SEL styleSelector = NSSelectorFromString(@"effectWithStyle:");
    UIVisualEffect *effect = [effectClass respondsToSelector:styleSelector]
        ? ((id (*)(id, SEL, NSInteger))objc_msgSend)(effectClass, styleSelector, 0)
        : [effectClass new];
    SEL interactiveSelector = NSSelectorFromString(@"setInteractive:");
    if (interactive && [effect respondsToSelector:interactiveSelector]) {
        effect = [effect copy];
        ((void (*)(id, SEL, BOOL))objc_msgSend)(effect, interactiveSelector, YES);
    }
    return effect;
}


// Glass whose touch area can be bigger than its shape (the miniplayer buttons are 56pt
// around a 36pt circle).
@interface YTKACEPlayerWrapGlass : UIVisualEffectView
@property(nonatomic) CGFloat touchOutset;
@end

@implementation YTKACEPlayerWrapGlass
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return CGRectContainsPoint(CGRectInset(self.bounds, -self.touchOutset, -self.touchOutset), point);
}
@end

#pragma mark - Controls inside the glass

// Like the top bar: YouTube's own control goes inside an interactive glass, so pressing
// it stretches the glass (with the icon) the way iOS's own buttons do. The glass's
// content uses the parent's coordinates, so YouTube keeps laying the control out as before.
static NSSet<NSString *> *YTKACEWrappedClasses(void) {
    static NSSet<NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = [NSSet setWithArray:@[@"YTPlaybackButton", @"YTTransportControlsButtonView",
                                      @"WatchTimestampView", @"WatchScrubbedTimestampView",
                                      @"YTWatchFloatingMiniplayerFrostedGlassCircularBackgroundView"]];
    });
    return names;
}

// The chapter pill is a generic YouTube button; only the one in the player bar.
static BOOL YTKACEIsChapterButton(UIView *owner) {
    static Class qtm;
    if (qtm == Nil) qtm = NSClassFromString(@"YTLightweightQTMButton");
    if (qtm == Nil || ![owner isKindOfClass:qtm]) return NO;
    for (UIView *current = owner.superview; current != nil; current = current.superview) {
        if ([NSStringFromClass(current.class) isEqualToString:@"YTInlinePlayerBarContainerView"]) return YES;
        if ([current isKindOfClass:UIWindow.class]) break;
    }
    return NO;
}

static BOOL YTKACEWrapsOwner(UIView *owner) {
    return owner != nil && ([YTKACEWrappedClasses() containsObject:NSStringFromClass(owner.class)] ||
                            YTKACEIsChapterButton(owner));
}


static BOOL YTKACEIsChapterButton(UIView *owner);

static BOOL YTKACEHasVisibleText(UIView *view, NSInteger depth) {
    if (view.hidden || view.alpha <= 0.01 || depth > 4) return NO;
    if ([view isKindOfClass:UILabel.class]) return ((UILabel *)view).text.length != 0;
    for (UIView *subview in view.subviews) {
        if (YTKACEHasVisibleText(subview, depth + 1)) return YES;
    }
    return NO;
}

// Without chapters YouTube leaves an empty chapter button; its glass shouldn't show.
// The same button class is used for live streams' Live pill, which keeps its text
// inside itself, so look inside the button too.
static BOOL YTKACEEmptyChapter(UIView *owner, UIVisualEffectView *wrap) {
    if (!YTKACEIsChapterButton(owner)) return NO;
    for (UIView *view in wrap.contentView.subviews) {
        if (YTKACEHasVisibleText(view, 0)) return NO;
    }
    return YES;
}

static BOOL YTKACEWrapSyncing;

// Keeps the glass on the control as YouTube moves, resizes, hides or fades it.
static void YTKACESyncWrap(UIView *owner) {
    UIVisualEffectView *wrap = objc_getAssociatedObject(owner, YTKACEPlayerWrapAssociation);
    if (wrap == nil || owner.superview != wrap.contentView || YTKACEWrapSyncing) return;
    YTKACEWrapSyncing = YES;
    wrap.hidden = owner.hidden || YTKACEEmptyChapter(owner, wrap);
    wrap.alpha = owner.alpha;
    // A disabled control (Disable Previous/Next) shouldn't stretch either.
    wrap.userInteractionEnabled = owner.userInteractionEnabled;
    // While iOS stretches the glass it sets a transform; moving it then undoes the stretch.
    if (CGAffineTransformIsIdentity(wrap.transform)) {
        CGRect frame = owner.frame;
        wrap.frame = frame;
        CGRect content = wrap.contentView.bounds;
        content.origin = frame.origin;
        wrap.contentView.bounds = content;
        wrap.layer.cornerRadius = MIN(CGRectGetWidth(frame), CGRectGetHeight(frame)) * 0.5;
    }
    YTKACEWrapSyncing = NO;
}


// YouTube draws the chapter pill's title and arrow as separate views on top of it;
// they go inside the glass too so they stretch with it.
static BOOL YTKACEIsMiniCircle(UIView *owner) {
    return [NSStringFromClass(owner.class) isEqualToString:@"YTWatchFloatingMiniplayerFrostedGlassCircularBackgroundView"];
}

static void YTKACEMoveCompanions(UIView *owner, UIVisualEffectView *wrap) {
    UIView *host = wrap.superview;
    if (host == nil) return;
    // The miniplayer circle is only a background; its button sits on top, centered on it.
    if (YTKACEIsMiniCircle(owner)) {
        CGPoint center = owner.center;
        for (UIView *view in host.subviews.copy) {
            if (view == wrap || view.hidden) continue;
            if (fabs(view.center.x - center.x) > 1.0 || fabs(view.center.y - center.y) > 1.0) continue;
            CGPoint viewCenter = view.center;
            [wrap.contentView addSubview:view];
            view.center = viewCenter;
            if ([wrap isKindOfClass:YTKACEPlayerWrapGlass.class]) {
                ((YTKACEPlayerWrapGlass *)wrap).touchOutset =
                    MAX(0.0, (CGRectGetWidth(view.bounds) - CGRectGetWidth(owner.bounds)) * 0.5);
            }
        }
        return;
    }
    if (!YTKACEIsChapterButton(owner)) return;
    CGRect pill = owner.frame;
    for (UIView *view in host.subviews.copy) {
        if (view == wrap || view.userInteractionEnabled) continue;
        if (![view isKindOfClass:UILabel.class] && ![view isKindOfClass:UIImageView.class]) continue;
        CGPoint middle = CGPointMake(CGRectGetMidX(view.frame), CGRectGetMidY(view.frame));
        if (!CGRectContainsPoint(pill, middle)) continue;
        CGRect frame = view.frame;
        [wrap.contentView addSubview:view];
        view.frame = frame;
    }
}

static void YTKACEWrapOwner(UIView *owner) {
    UIVisualEffectView *wrap = objc_getAssociatedObject(owner, YTKACEPlayerWrapAssociation);
    if (wrap == nil) {
        UIVisualEffect *effect = YTKACEPlayerGlassEffect(YES);
        if (effect == nil) return;
        wrap = [[YTKACEPlayerWrapGlass alloc] initWithEffect:effect];
        // YouTube's player buttons stay dark in light mode too; light glass would wash out the white icons.
        wrap.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        wrap.userInteractionEnabled = YES;
        wrap.clipsToBounds = NO;
        wrap.layer.cornerCurve = kCACornerCurveContinuous;
        // Player icons are white; without this they take the glass's grey tint.
        wrap.contentView.tintColor = UIColor.whiteColor;
        objc_setAssociatedObject(owner, YTKACEPlayerWrapAssociation, wrap, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (owner.superview != wrap.contentView) {
        UIView *host = owner.superview;
        if (host == nil) return;
        [host insertSubview:wrap belowSubview:owner];
        CGPoint center = owner.center;
        [wrap.contentView addSubview:owner];
        owner.center = center;
    }
    YTKACEMoveCompanions(owner, wrap);
    YTKACESyncWrap(owner);
}


// Controls whose parent lays out its own children (the fullscreen button sits in a row
// that does) keep their place: the glass goes inside the control and its contents move
// into the glass instead.
static BOOL YTKACEWrapsInside(UIView *owner) {
    return owner != nil && [NSStringFromClass(owner.class) isEqualToString:@"YTEnterExitFullscreenButtonView"];
}


// YouTube draws some icons with blend filters meant for its frosted background; inside
// the glass they blend with nothing and turn invisible.
static void YTKACEClearBlendFilters(CALayer *layer, NSInteger depth) {
    if (layer == nil || depth > 6) return;
    if (layer.compositingFilter != nil) layer.compositingFilter = nil;
    for (CALayer *sublayer in layer.sublayers) YTKACEClearBlendFilters(sublayer, depth + 1);
}


static void YTKACESyncInnerWrap(UIView *owner) {
    UIVisualEffectView *wrap = objc_getAssociatedObject(owner, YTKACEPlayerWrapAssociation);
    if (wrap == nil || wrap.superview != owner) return;
    for (UIView *subview in owner.subviews.copy) {
        if (subview == wrap) continue;
        CGRect frame = subview.frame;
        [wrap.contentView addSubview:subview];
        subview.frame = frame;
    }
    for (UIView *subview in wrap.contentView.subviews.copy) {
        YTKACEClearBlendFilters(subview.layer, 0);
        // YouTube's frosted background has to stay behind the icon.
        if ([NSStringFromClass(subview.class) isEqualToString:@"YTFrostedGlassView"]) {
            [wrap.contentView sendSubviewToBack:subview];
        }
    }

    if (owner.subviews.firstObject != wrap) [owner sendSubviewToBack:wrap];
    if (!CGAffineTransformIsIdentity(wrap.transform)) return;
    wrap.frame = owner.bounds;
    wrap.layer.cornerRadius = MIN(CGRectGetWidth(owner.bounds), CGRectGetHeight(owner.bounds)) * 0.5;
}

static void YTKACEWrapInside(UIView *owner) {
    UIVisualEffectView *wrap = objc_getAssociatedObject(owner, YTKACEPlayerWrapAssociation);
    if (wrap == nil) {
        UIVisualEffect *effect = YTKACEPlayerGlassEffect(YES);
        if (effect == nil) return;
        wrap = [[UIVisualEffectView alloc] initWithEffect:effect];
        // YouTube's player buttons stay dark in light mode too; light glass would wash out the white icons.
        wrap.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        wrap.userInteractionEnabled = YES;
        wrap.clipsToBounds = NO;
        wrap.layer.cornerCurve = kCACornerCurveContinuous;
        // Player icons are white; without this they take the glass's grey tint.
        wrap.contentView.tintColor = UIColor.whiteColor;
        objc_setAssociatedObject(owner, YTKACEPlayerWrapAssociation, wrap, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (wrap.superview != owner) {
        [owner insertSubview:wrap atIndex:0];
    }
    owner.clipsToBounds = NO;
    YTKACESyncInnerWrap(owner);
}

static BOOL YTKACEIsFullscreenActionPill(UIView *owner);
static BOOL YTKACEIsPortal(UIView *view) {
    static Class portalClass;
    if (portalClass == Nil) portalClass = NSClassFromString(@"_UIPortalView");
    return portalClass != Nil && [view isKindOfClass:portalClass];
}

// Portals that ended up straight in YouTube's bar (left over from an older unwrap).
static void YTKACERemoveStrayPortals(UIView *owner) {
    for (UIView *view in owner.subviews.copy) {
        if (YTKACEIsPortal(view)) [view removeFromSuperview];
    }
}
// Puts YouTube's control back where it was when player glass is turned off.
static void YTKACEUnwrapOwner(UIView *owner) {
    UIVisualEffectView *wrap = objc_getAssociatedObject(owner, YTKACEPlayerWrapAssociation);
    if (wrap == nil) return;
    // A pill wrap only holds portals of the buttons: drop it, never move them into YouTube's bar
    // (on iPhone the bar stops looking like a fullscreen pill while it leaves fullscreen).
    BOOL pill = objc_getAssociatedObject(owner, YTKACEPillPortalsAssociation) != nil || YTKACEIsFullscreenActionPill(owner);
    objc_setAssociatedObject(owner, YTKACEPillPortalsAssociation, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (pill) {
        [wrap removeFromSuperview];
        YTKACERemoveStrayPortals(owner);
        return;
    }
    if (wrap.superview == owner) {
        for (UIView *subview in wrap.contentView.subviews.copy) {
            CGRect frame = subview.frame;
            [owner addSubview:subview];
            subview.frame = frame;
        }
    } else if (owner.superview == wrap.contentView && wrap.superview != nil) {
        UIView *host = wrap.superview;
        CGPoint center = owner.center;
        [host insertSubview:owner aboveSubview:wrap];
        owner.center = center;
    }
    [wrap removeFromSuperview];
}

#define YTKACE_OWNER_HOOKS(Name) \
    static IMP Original##Name##SetFrame, Original##Name##SetCenter, Original##Name##SetBounds, \
        Original##Name##SetAlpha, Original##Name##SetHidden; \
    static void YTKACE##Name##SetFrame(UIView *r, SEL s, CGRect v) { \
        ((void (*)(id, SEL, CGRect))Original##Name##SetFrame)(r, s, v); YTKACESyncWrap(r); } \
    static void YTKACE##Name##SetCenter(UIView *r, SEL s, CGPoint v) { \
        ((void (*)(id, SEL, CGPoint))Original##Name##SetCenter)(r, s, v); YTKACESyncWrap(r); } \
    static void YTKACE##Name##SetBounds(UIView *r, SEL s, CGRect v) { \
        ((void (*)(id, SEL, CGRect))Original##Name##SetBounds)(r, s, v); YTKACESyncWrap(r); } \
    static void YTKACE##Name##SetAlpha(UIView *r, SEL s, CGFloat v) { \
        ((void (*)(id, SEL, CGFloat))Original##Name##SetAlpha)(r, s, v); YTKACESyncWrap(r); } \
    static void YTKACE##Name##SetHidden(UIView *r, SEL s, BOOL v) { \
        ((void (*)(id, SEL, BOOL))Original##Name##SetHidden)(r, s, v); YTKACESyncWrap(r); } \
    static void YTKACEInstall##Name##Hooks(NSString *cls) { \
        YTKACEInstallInstanceHook(cls, @"setFrame:", (IMP)YTKACE##Name##SetFrame, &Original##Name##SetFrame); \
        YTKACEInstallInstanceHook(cls, @"setCenter:", (IMP)YTKACE##Name##SetCenter, &Original##Name##SetCenter); \
        YTKACEInstallInstanceHook(cls, @"setBounds:", (IMP)YTKACE##Name##SetBounds, &Original##Name##SetBounds); \
        YTKACEInstallInstanceHook(cls, @"setAlpha:", (IMP)YTKACE##Name##SetAlpha, &Original##Name##SetAlpha); \
        YTKACEInstallInstanceHook(cls, @"setHidden:", (IMP)YTKACE##Name##SetHidden, &Original##Name##SetHidden); \
    }

YTKACE_OWNER_HOOKS(Playback)
YTKACE_OWNER_HOOKS(Transport)
YTKACE_OWNER_HOOKS(Fullscreen)
YTKACE_OWNER_HOOKS(Timestamp)
YTKACE_OWNER_HOOKS(Scrubbed)
YTKACE_OWNER_HOOKS(Chapter)
YTKACE_OWNER_HOOKS(MiniCircle)

static IMP OriginalInnerLayout;
static void YTKACEInnerLayout(UIView *receiver, SEL selector) {
    ((void (*)(id, SEL))OriginalInnerLayout)(receiver, selector);
    YTKACESyncInnerWrap(receiver);
}


#pragma mark - Texture pills (fullscreen action bar)

// The fullscreen action bar's pills are Texture views, and Texture deletes any of its
// views moved elsewhere. So the glass goes on top and shows the buttons through live
// portals (which hide the real ones); touches on a portal go to the real button.

static BOOL YTKACEIsFullscreenActionPill(UIView *owner) {
    if (![NSStringFromClass(owner.class) isEqualToString:@"_ASDisplayView"]) return NO;
    NSUInteger depth = 0;
    for (UIView *current = owner.superview; current != nil && depth < 4; current = current.superview, depth++) {
        if ([NSStringFromClass(current.class) isEqualToString:@"YTFullscreenActionsView"]) return YES;
    }
    return NO;
}


// The glass keeps the touch (so iOS stretches it); a tap runs the tap recognizer of the
// YouTube button under the finger directly.
@interface YTKACEPillTap : NSObject
+ (instancetype)shared;
@end

@implementation YTKACEPillTap
+ (instancetype)shared {
    static YTKACEPillTap *tap;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ tap = [YTKACEPillTap new]; });
    return tap;
}

static BOOL YTKACERunTapRecognizer(UIView *view) {
    for (UIGestureRecognizer *recognizer in view.gestureRecognizers) {
        if (![recognizer isKindOfClass:UITapGestureRecognizer.class] || !recognizer.enabled) continue;
        NSArray *targets = nil;
        @try { targets = [recognizer valueForKey:@"_targets"]; } @catch (__unused NSException *exception) {}
        for (id entry in targets) {
            id target = nil;
            @try { target = [entry valueForKey:@"_target"]; } @catch (__unused NSException *exception) {}
            Ivar ivar = class_getInstanceVariable([entry class], "_action");
            SEL action = ivar != NULL ? *(SEL *)((uint8_t *)(__bridge void *)entry + ivar_getOffset(ivar)) : NULL;
            if (target == nil || action == NULL || ![target respondsToSelector:action]) continue;
            ((void (*)(id, SEL, id))objc_msgSend)(target, action, recognizer);
            return YES;
        }
    }
    return NO;
}

// A Texture control (ASControlNode) has no tap recognizer: it fires on touch up.
static BOOL YTKACEPressNodeControl(UIView *view) {
    SEL nodeGetter = NSSelectorFromString(@"asyncdisplaykit_node");
    id node = [view respondsToSelector:nodeGetter] ? ((id (*)(id, SEL))objc_msgSend)(view, nodeGetter) : nil;
    Class control = NSClassFromString(@"ASControlNode");
    SEL send = NSSelectorFromString(@"sendActionsForControlEvents:withEvent:");
    if (node == nil || control == Nil || ![node isKindOfClass:control] || ![node respondsToSelector:send]) return NO;
    // ASControlNodeEventTouchUpInside
    ((void (*)(id, SEL, NSUInteger, id))objc_msgSend)(node, send, 1 << 6, nil);
    return YES;
}

- (void)tapped:(UITapGestureRecognizer *)recognizer {
    UIView *glass = recognizer.view;
    UIView *pill = glass.superview;
    CGPoint point = [recognizer locationInView:pill];
    UIView *button = nil;
    UIView *picked = nil;
    for (UIView *view in pill.subviews.reverseObjectEnumerator) {
        if (view == glass || YTKACEIsPortal(view) || [NSStringFromClass(view.class) isEqualToString:@"YTFrostedGlassView"]) continue;
        if (!CGRectContainsPoint(view.frame, point)) continue;
        picked = view;
        button = [view hitTest:[pill convertPoint:point toView:view] withEvent:nil] ?: view;
        break;
    }
    YTKACEDebugLog(@"pilltap", @"pill=%@ %@ at %@ subviews=%lu picked=%@ %@ button=%@ window=%d",
        NSStringFromClass(pill.class), NSStringFromCGRect(pill.bounds), NSStringFromCGPoint(point),
        (unsigned long)pill.subviews.count, NSStringFromClass(picked.class), NSStringFromCGRect(picked.frame),
        NSStringFromClass(button.class), pill.window != nil);
    for (UIView *current = button; current != nil && current != pill.superview; current = current.superview) {
        if (YTKACERunTapRecognizer(current)) {
            YTKACEDebugLog(@"pilltap", @"ran recognizer on %@", NSStringFromClass(current.class));
            return;
        }
    }
    // No tap recognizer (YouTube can rebuild the bar's buttons as plain controls): press the control itself.
    for (UIView *current = button; current != nil && current != pill.superview; current = current.superview) {
        if ([current isKindOfClass:UIControl.class] && ((UIControl *)current).enabled) {
            [(UIControl *)current sendActionsForControlEvents:UIControlEventTouchUpInside];
            YTKACEDebugLog(@"pilltap", @"pressed control %@", NSStringFromClass(current.class));
            return;
        }
        if (YTKACEPressNodeControl(current)) {
            YTKACEDebugLog(@"pilltap", @"pressed node of %@", NSStringFromClass(current.class));
            return;
        }
    }
    BOOL activated = picked != nil && [button ?: picked accessibilityActivate];
    YTKACEDebugLog(@"pilltap", @"no handler found activated=%d", activated);
}
@end

static UIView *YTKACEMakePortal(UIView *source) {
    Class portalClass = NSClassFromString(@"_UIPortalView");
    SEL init = NSSelectorFromString(@"initWithSourceView:");
    if (portalClass == Nil || ![portalClass instancesRespondToSelector:init]) return nil;
    UIView *portal = ((id (*)(id, SEL, id))objc_msgSend)([portalClass alloc], init, source);
    @try {
        [portal setValue:@YES forKey:@"hidesSourceView"];
        [portal setValue:@YES forKey:@"matchesAlpha"];
        [portal setValue:@NO forKey:@"allowsHitTesting"];
    } @catch (__unused NSException *exception) {}
    return portal;
}

static void YTKACESyncPill(UIView *owner) {
    UIVisualEffectView *wrap = objc_getAssociatedObject(owner, YTKACEPlayerWrapAssociation);
    if (wrap == nil) return;
    if (wrap.superview != owner) [owner addSubview:wrap];
    else if (owner.subviews.lastObject != wrap) [owner bringSubviewToFront:wrap];
    NSMapTable<UIView *, UIView *> *portals = objc_getAssociatedObject(owner, YTKACEPillPortalsAssociation);
    if (portals == nil) {
        portals = [NSMapTable weakToStrongObjectsMapTable];
        objc_setAssociatedObject(owner, YTKACEPillPortalsAssociation, portals, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    YTKACERemoveStrayPortals(owner);
    NSHashTable<UIView *> *shown = [NSHashTable weakObjectsHashTable];
    for (UIView *view in owner.subviews) {
        if (view == wrap || [NSStringFromClass(view.class) isEqualToString:@"YTFrostedGlassView"]) continue;
        UIView *portal = [portals objectForKey:view];
        if (portal == nil) {
            portal = YTKACEMakePortal(view);
            if (portal == nil) continue;
            [portals setObject:portal forKey:view];
        }
        if (portal.superview != wrap.contentView) [wrap.contentView addSubview:portal];
        portal.frame = view.frame;
        [shown addObject:portal];
    }
    for (UIView *source in portals.keyEnumerator.allObjects) {
        if (source.superview != owner) [[portals objectForKey:source] removeFromSuperview];
    }
    // A copy whose view is gone (YouTube rebuilt the pill going back into fullscreen) goes too;
    // otherwise its last picture stays in the glass next to the new one.
    for (UIView *view in wrap.contentView.subviews.copy) {
        if (YTKACEIsPortal(view) && ![shown containsObject:view]) {
            [view removeFromSuperview];
        }
    }
    if (!CGAffineTransformIsIdentity(wrap.transform)) return;
    wrap.frame = owner.bounds;
    wrap.layer.cornerRadius = MIN(CGRectGetWidth(owner.bounds), CGRectGetHeight(owner.bounds)) * 0.5;
}

static void YTKACEWrapPill(UIView *owner) {
    UIVisualEffectView *wrap = objc_getAssociatedObject(owner, YTKACEPlayerWrapAssociation);
    if (wrap == nil) {
        UIVisualEffect *effect = YTKACEPlayerGlassEffect(YES);
        if (effect == nil) return;
        wrap = [[UIVisualEffectView alloc] initWithEffect:effect];
        // YouTube's player buttons stay dark in light mode too; light glass would wash out the white icons.
        wrap.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        wrap.userInteractionEnabled = YES;
        wrap.clipsToBounds = NO;
        wrap.layer.cornerCurve = kCACornerCurveContinuous;
        wrap.contentView.tintColor = UIColor.whiteColor;
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:YTKACEPillTap.shared
                                                                              action:@selector(tapped:)];
        tap.cancelsTouchesInView = NO;
        [wrap addGestureRecognizer:tap];
        objc_setAssociatedObject(owner, YTKACEPlayerWrapAssociation, wrap, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    owner.clipsToBounds = NO;
    YTKACESyncPill(owner);
}

// Called from the shared Texture view layout hook (ShortsHooks.mm).
extern "C" void YTKACEPlayerGlassNodeLayout(UIView *receiver) {
    if (objc_getAssociatedObject(receiver, YTKACEPillPortalsAssociation) != nil) YTKACESyncPill(receiver);
}

#pragma mark - Frosted backgrounds

// The card at the top right of a video (a suggested video or playlist) paints a
// dark box with small corners behind the frosted background. Our glass is round,
// so the box would stick out around it.
static const void *YTKACECardColorAssociation = &YTKACECardColorAssociation;

static void YTKACESetCardBoxHidden(UIView *receiver, BOOL hidden) {
    SEL nodeSelector = NSSelectorFromString(@"asyncdisplaykit_node");
    UIView *card = receiver.superview;
    if (![card respondsToSelector:nodeSelector]) return;
    id node = ((id (*)(id, SEL))objc_msgSend)(card, nodeSelector);
    if (![NSStringFromClass([node class]) isEqualToString:@"ELMContainerNode"]) return;
    UIColor *color = ((id (*)(id, SEL))objc_msgSend)(node, @selector(backgroundColor));
    UIColor *saved = objc_getAssociatedObject(node, YTKACECardColorAssociation);
    if (hidden ? color == nil || CGColorGetAlpha(color.CGColor) < 0.01 : saved == nil) return;
    objc_setAssociatedObject(node, YTKACECardColorAssociation, hidden ? color : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ((void (*)(id, SEL, id))objc_msgSend)(node, @selector(setBackgroundColor:), hidden ? UIColor.clearColor : saved);
}

static void YTKACEApplyFrostedGlass(UIView *receiver) {
    UIVisualEffectView *glass = objc_getAssociatedObject(receiver, YTKACEPlayerGlassAssociation);
    UIView *owner = receiver.superview;
    UIVisualEffectView *wrap = objc_getAssociatedObject(owner, YTKACEPlayerWrapAssociation);
    BOOL enabled = YTKACELiquidGlassAvailable() && YTKACEFeatureEnabled(@"YTKACE.Preference.Glass.Player");
    BOOL wanted = enabled && YTKACEInPlayerControls(receiver);
    if (!wanted) {
        if (glass != nil || wrap != nil) {
            [glass removeFromSuperview];
            if (wrap != nil) YTKACEUnwrapOwner(owner);
            for (UIView *layer in YTKACEFrostedLayers(receiver)) layer.alpha = 1.0;
            YTKACESetCardBoxHidden(receiver, NO);
        }
        return;
    }
    for (UIView *layer in YTKACEFrostedLayers(receiver)) layer.alpha = 0.0;
    receiver.backgroundColor = UIColor.clearColor;
    // Already inside one of our glasses (moved there with its control): that glass is the background.
    if ([owner isKindOfClass:NSClassFromString(@"_UIVisualEffectContentView")]) {
        [glass removeFromSuperview];
        return;
    }
    if (YTKACEIsFullscreenActionPill(owner)) {
        [glass removeFromSuperview];
        __weak UIView *weakOwner = owner;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIView *strong = weakOwner;
            if (strong.window != nil) YTKACEWrapPill(strong);
        });
        return;
    }
    if (YTKACEWrapsInside(owner)) {
        [glass removeFromSuperview];
        __weak UIView *weakOwner = owner;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIView *strong = weakOwner;
            if (strong.window != nil) YTKACEWrapInside(strong);
        });
        return;
    }
    if (YTKACEWrapsOwner(owner)) {
        // The glass around the control replaces the frosted background. Moving the control
        // waits until YouTube's layout pass is done.
        [glass removeFromSuperview];
        __weak UIView *weakOwner = owner;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIView *strong = weakOwner;
            if (strong.window != nil) YTKACEWrapOwner(strong);
        });
        return;
    }
    if (glass == nil) {
        UIVisualEffect *effect = YTKACEPlayerGlassEffect(NO);
        if (effect == nil) return;
        glass = [[UIVisualEffectView alloc] initWithEffect:effect];
        // YouTube's player buttons stay dark in light mode too; light glass would wash out the white icons.
        glass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        glass.userInteractionEnabled = NO;
        glass.layer.cornerCurve = kCACornerCurveContinuous;
        glass.clipsToBounds = YES;
        objc_setAssociatedObject(receiver, YTKACEPlayerGlassAssociation, glass, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (glass.superview != receiver) [receiver insertSubview:glass atIndex:0];
    glass.frame = receiver.bounds;
    YTKACESetCardBoxHidden(receiver, YES);
    CGFloat radius = receiver.layer.cornerRadius;
    CGFloat capsule = MIN(CGRectGetWidth(receiver.bounds), CGRectGetHeight(receiver.bounds)) * 0.5;
    glass.layer.cornerRadius = radius > 0.0 ? MIN(radius, capsule) : capsule;
}

static void YTKACEFrostedLayout(UIView *receiver, SEL selector) {
    if (OriginalFrostedLayout != NULL) ((void (*)(id, SEL))OriginalFrostedLayout)(receiver, selector);
    YTKACEApplyFrostedGlass(receiver);
}

static void YTKACEFrostedMoveToWindow(UIView *receiver, SEL selector) {
    if (OriginalFrostedMoveToWindow != NULL) ((void (*)(id, SEL))OriginalFrostedMoveToWindow)(receiver, selector);
    if (receiver.window != nil) [receiver setNeedsLayout];
}

__attribute__((constructor)) static void YTKACEInstallPlayerGlass(void) {
    if (!YTKACELiquidGlassAvailable()) return;
    YTKACEInstallInstanceHook(@"YTFrostedGlassView", @"layoutSubviews",
                              (IMP)YTKACEFrostedLayout, &OriginalFrostedLayout);
    YTKACEInstallInstanceHook(@"YTFrostedGlassView", @"didMoveToWindow",
                              (IMP)YTKACEFrostedMoveToWindow, &OriginalFrostedMoveToWindow);
    YTKACEInstallPlaybackHooks(@"YTPlaybackButton");
    YTKACEInstallTransportHooks(@"YTTransportControlsButtonView");
    YTKACEInstallFullscreenHooks(@"YTEnterExitFullscreenButtonView");
    YTKACEInstallInstanceHook(@"YTEnterExitFullscreenButtonView", @"layoutSubviews",
                              (IMP)YTKACEInnerLayout, &OriginalInnerLayout);
    YTKACEInstallTimestampHooks(@"WatchTimestampView");
    YTKACEInstallScrubbedHooks(@"WatchScrubbedTimestampView");
    YTKACEInstallChapterHooks(@"YTLightweightQTMButton");
    YTKACEInstallMiniCircleHooks(@"YTWatchFloatingMiniplayerFrostedGlassCircularBackgroundView");
}
