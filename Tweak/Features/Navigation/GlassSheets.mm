#import "../../YTKACE.h"
#import "../Downloads/DownloadLog.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../../UI/OverlayButtonHost.h"

#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>

static IMP OriginalSheetLayout;
static IMP OriginalSheetAppear;
static IMP OriginalContextualAppear;
static IMP OriginalSheetWillAppear;
static IMP OriginalModalShow;
static IMP OriginalModalReposition;
static IMP OriginalContextualWillAppear;
static IMP OriginalContextualLayout;

static const void *YTKACESheetGlassAssociation = &YTKACESheetGlassAssociation;

static BOOL YTKACESheetGlassEnabled(void) {
    return YTKACELiquidGlassAvailable() && YTKACEFeatureEnabled(@"YTKACE.Preference.Glass.Menus");
}

static UIView *YTKACEFindViewOfClass(UIView *root, NSString *name) {
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    while (queue.count != 0) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if ([NSStringFromClass(view.class) isEqualToString:name]) return view;
        [queue addObjectsFromArray:view.subviews];
    }
    return nil;
}

static BOOL YTKACEColorIsSolid(UIColor *color) {
    CGFloat red = 0.0, green = 0.0, blue = 0.0, alpha = 0.0;
    return color != nil && [color getRed:&red green:&green blue:&blue alpha:&alpha] && alpha > 0.3;
}

// Some of YouTube's labels paint their own solid background in the sheet's old
// color (white or black), which shows as a box on glass. Badges and chips use
// real colors, so only plain gray backgrounds are cleared.
static BOOL YTKACEIsPlainLabelBackground(UIView *view) {
    if (![view isKindOfClass:UILabel.class]) return NO;
    CGFloat red = 0.0, green = 0.0, blue = 0.0, alpha = 0.0;
    if (![view.backgroundColor getRed:&red green:&green blue:&blue alpha:&alpha] || alpha <= 0.3) return NO;
    return fabs(red - green) < 0.02 && fabs(green - blue) < 0.02;
}

static BOOL YTKACEIsSheetContainer(UIView *view) {
    static NSSet<NSString *> *names;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        names = [NSSet setWithArray:@[@"YTDraggableView", @"YTDialogContainerScrollView", @"GOODialogView",
                                      @"YTContextualWrapView", @"YTActionSheetHeaderView", @"UIScrollView",
                                      @"GOODialogContentView", @"YTMinimumWidthDialogView"]];
    });
    return [names containsObject:NSStringFromClass(view.class)];
}

static BOOL YTKACEIsELMRoot(UIView *view) {
    return [NSStringFromClass(view.class) hasSuffix:@"ELMView"];
}

static BOOL YTKACEIsELMView(UIView *view) {
    NSString *name = NSStringFromClass(view.class);
    return YTKACEIsELMRoot(view) || [name hasPrefix:@"_AS"] || [name hasPrefix:@"AS"];
}

static void YTKACEClearELMBackground(UIView *view, UIView *sheet, NSInteger depth) {
    if (depth > 4) return;
    for (UIView *subview in view.subviews) {
        if (![NSStringFromClass(subview.class) isEqualToString:@"_ASDisplayView"]) continue;
        if (YTKACEColorIsSolid(subview.backgroundColor) &&
            CGRectGetWidth(subview.bounds) >= CGRectGetWidth(sheet.bounds) * 0.9 &&
            CGRectGetHeight(subview.bounds) >= 40.0) {
            id node = nil;
            @try { node = [subview valueForKey:@"asyncdisplaykit_node"]; } @catch (__unused NSException *exception) {}
            if ([node respondsToSelector:@selector(setBackgroundColor:)]) {
                ((void (*)(id, SEL, id))objc_msgSend)(node, @selector(setBackgroundColor:), UIColor.clearColor);
            } else {
                subview.backgroundColor = UIColor.clearColor;
            }
        }
        YTKACEClearELMBackground(subview, sheet, depth + 1);
    }
}

static void YTKACEClearSheetBackgrounds(UIView *view, UIView *sheet, UIView *glass, NSInteger depth) {
    if (depth > 10) return;
    for (UIView *subview in view.subviews) {
        if (subview == glass) continue;
        if (YTKACEIsELMRoot(subview)) {
            YTKACEClearELMBackground(subview, sheet, 0);
            continue;
        }
        if (YTKACEIsELMView(subview)) continue;
        if ((YTKACEIsSheetContainer(subview) && YTKACEColorIsSolid(subview.backgroundColor)) ||
            YTKACEIsPlainLabelBackground(subview)) {
            subview.backgroundColor = UIColor.clearColor;
        }
        YTKACEClearSheetBackgrounds(subview, sheet, glass, depth + 1);
    }
}

static UIVisualEffect *YTKACESheetGlassEffect(void) {
    Class effectClass = NSClassFromString(@"UIGlassEffect");
    SEL styleSelector = NSSelectorFromString(@"effectWithStyle:");
    return [effectClass respondsToSelector:styleSelector]
        ? ((id (*)(id, SEL, NSInteger))objc_msgSend)(effectClass, styleSelector, 0)
        : [effectClass new];
}

static void YTKACEClearShadows(UIView *view, UIView *stop) {
    for (UIView *current = view; current != nil && current != stop; current = current.superview) {
        if (current.layer.shadowOpacity > 0.0) current.layer.shadowOpacity = 0.0;
    }
}

static void YTKACEApplyPanelGlass(UIView *sheet, CGFloat fallbackRadius);


#pragma mark - Native sheets for YouTube's bottom sheets

// With glass menus on, YouTube's bottom sheets go up as iOS's own sheet: real glass,
// the system's motion, grabber and drag. YouTube's sheet (and its rows) stays as is.
static const void *YTKACENativeSheetAssociation = &YTKACENativeSheetAssociation;

static BOOL YTKACEIsNativeSheet(UIViewController *controller) {
    return objc_getAssociatedObject(controller, YTKACENativeSheetAssociation) != nil;
}

static UIView *YTKACESheetPanel(UIViewController *sheet) {
    SEL getter = NSSelectorFromString(@"draggableView");
    UIView *panel = [sheet respondsToSelector:getter] ? ((id (*)(id, SEL))objc_msgSend)(sheet, getter) : nil;
    return [panel isKindOfClass:UIView.class] ? panel : nil;
}

// YouTube's panel inside the native sheet: no dimming, no own background or grabber,
// pinned to the top, and not draggable itself (the native sheet does that).

static const void *YTKACESheetWidthAssociation = &YTKACESheetWidthAssociation;
// YouTube's hidden sheet under one of our row sheets, once a row was picked from ours.
static const void *YTKACEPickedSheetAssociation = &YTKACEPickedSheetAssociation;

// YouTube's own sheet width (its content lays out narrower than iOS's sheet on iPad).
static CGFloat YTKACEYouTubeSheetWidth(UIViewController *sheet) {
    NSNumber *saved = objc_getAssociatedObject(sheet, YTKACESheetWidthAssociation);
    if (saved != nil) return saved.doubleValue;
    UIView *container = YTKACEFindViewOfClass(sheet.view, @"YTSheetContainerView");
    CGFloat width = CGRectGetWidth(container.bounds);
    UIWindow *window = sheet.view.window;
    CGFloat screenWidth = CGRectGetWidth(window != nil ? window.bounds : UIScreen.mainScreen.bounds);
    if (width > 1.0 && width < screenWidth - 1.0) {
        objc_setAssociatedObject(sheet, YTKACESheetWidthAssociation, @(width), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return width;
    }
    return 0.0;
}

// iOS sizes the sheet from its own layout; the sheet's view is set to YouTube's width
// (narrower in landscape, wider in portrait), kept centered, as iOS sets its frame.
static NSMapTable<UIView *, NSNumber *> *YTKACENarrowViews(void) {
    static NSMapTable *table;
    if (table == nil) table = [NSMapTable weakToStrongObjectsMapTable];
    return table;
}

static IMP OriginalShadowSetFrame, OriginalShadowSetBounds;

static void YTKACEShadowSetFrame(UIView *receiver, SEL selector, CGRect frame) {
    NSNumber *width = [YTKACENarrowViews() objectForKey:receiver];
    if (width != nil) {
        // iOS keeps its own x once it adopts our width, so center on the container instead.
        CGFloat superWidth = CGRectGetWidth(receiver.superview.bounds);
        CGFloat midX = superWidth > width.doubleValue ? superWidth * 0.5 : CGRectGetMidX(frame);
        frame = CGRectMake(midX - width.doubleValue * 0.5, CGRectGetMinY(frame),
                           width.doubleValue, CGRectGetHeight(frame));
    }
    ((void (*)(id, SEL, CGRect))OriginalShadowSetFrame)(receiver, selector, frame);
}

static void YTKACEShadowSetBounds(UIView *receiver, SEL selector, CGRect bounds) {
    NSNumber *width = [YTKACENarrowViews() objectForKey:receiver];
    if (width != nil) bounds.size.width = width.doubleValue;
    ((void (*)(id, SEL, CGRect))OriginalShadowSetBounds)(receiver, selector, bounds);
}

static void YTKACENarrowNativeSheet(UIViewController *sheet) {
    CGFloat width = YTKACEYouTubeSheetWidth(sheet);
    UIView *view = sheet.presentationController.presentedView;
    if (width < 1.0 || view == nil || [YTKACENarrowViews() objectForKey:view] != nil) return;
    // Already YouTube's width (iPhone): leave iOS's sheet alone.
    if (fabs(CGRectGetWidth(view.bounds) - width) < 1.0) return;
    [YTKACENarrowViews() setObject:@(width) forKey:view];
    view.frame = view.frame;
}

// YouTube's sticky footer (Save to playlist's New playlist) sits over the end of the list,
// hidden behind the sheet's solid color. With the color cleared for glass, the rows showed
// through the button; stop the list at the footer like YouTube's sheet looks without glass.
static void YTKACEClipListAboveFooter(UIView *panel) {
    UIView *dialog = YTKACEFindViewOfClass(panel, @"YTDialogContainerScrollView");
    UIView *draggable = dialog.superview;
    UIView *container = draggable.superview;
    if (dialog == nil || container == nil) return;
    CGFloat footerTop = CGFLOAT_MAX;
    for (UIView *sibling in container.subviews) {
        if (sibling == draggable || sibling.hidden || sibling.alpha < 0.01) continue;
        CGRect frame = sibling.frame;
        if (CGRectGetWidth(frame) < CGRectGetWidth(container.bounds) * 0.8 || CGRectGetHeight(frame) < 30.0) continue;
        if (CGRectGetMaxY(frame) < CGRectGetHeight(container.bounds) - 2.0) continue;  // footers sit at the bottom
        footerTop = MIN(footerTop, CGRectGetMinY(frame));
    }
    // Mask the list's parent: it doesn't scroll, so the mask stays put while the rows move.
    CGFloat visible = footerTop == CGFLOAT_MAX ? CGFLOAT_MAX
        : [container convertPoint:CGPointMake(0.0, footerTop) toView:draggable].y;
    if (visible <= 0.0 || visible >= CGRectGetHeight(draggable.bounds) - 0.5) {
        draggable.layer.mask = nil;
        return;
    }
    CALayer *mask = draggable.layer.mask ?: [CALayer layer];
    mask.backgroundColor = UIColor.blackColor.CGColor;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    mask.frame = CGRectMake(0.0, 0.0, CGRectGetWidth(draggable.bounds), visible);
    [CATransaction commit];
    draggable.layer.mask = mask;
}

// YouTube's own sheet (kept on iPhone landscape) has its sticky footer (Save to playlist's
// New playlist) next to the panel, not in it, so the footer kept its solid color under glass.
// Clear it like the panel, and stop the list at the footer. The panel's glass is in the same
// view as the list, so the list's own scroll view is clipped (kept in place as it scrolls).
static const void *YTKACEFooterClipAssociation = &YTKACEFooterClipAssociation;
static IMP OriginalDialogSetBounds;

static void YTKACEUpdateFooterClip(UIView *list) {
    NSNumber *visible = objc_getAssociatedObject(list, YTKACEFooterClipAssociation);
    if (visible == nil) return;
    CALayer *mask = list.layer.mask ?: [CALayer layer];
    mask.backgroundColor = UIColor.blackColor.CGColor;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    mask.frame = CGRectMake(0.0, CGRectGetMinY(list.bounds), CGRectGetWidth(list.bounds), visible.doubleValue);
    [CATransaction commit];
    list.layer.mask = mask;
}

static void YTKACEDialogSetBounds(UIView *receiver, SEL selector, CGRect bounds) {
    ((void (*)(id, SEL, CGRect))OriginalDialogSetBounds)(receiver, selector, bounds);
    YTKACEUpdateFooterClip(receiver);
}

static void YTKACEClearSheetFooter(UIView *sheet) {
    UIView *container = sheet.superview;
    UIView *list = YTKACEFindViewOfClass(sheet, @"YTDialogContainerScrollView");
    if (container == nil || list == nil) return;
    CGFloat footerTop = CGFLOAT_MAX;
    for (UIView *sibling in container.subviews) {
        if (sibling == sheet || sibling.hidden || sibling.alpha < 0.01) continue;
        CGRect frame = sibling.frame;
        if (CGRectGetWidth(frame) < CGRectGetWidth(container.bounds) * 0.8 || CGRectGetHeight(frame) < 30.0) continue;
        if (CGRectGetMaxY(frame) < CGRectGetHeight(container.bounds) - 2.0) continue;
        footerTop = MIN(footerTop, CGRectGetMinY(frame));
        if (YTKACEColorIsSolid(sibling.backgroundColor)) {
            YTKACEDebugLog(@"sheetglass", @"cleared footer %@ %@", NSStringFromClass(sibling.class), NSStringFromCGRect(frame));
            sibling.backgroundColor = UIColor.clearColor;
        }
        if (YTKACEIsELMRoot(sibling)) YTKACEClearELMBackground(sibling, sheet, 0);
        else YTKACEClearSheetBackgrounds(sibling, sheet, nil, 0);
    }
    CGFloat visible = footerTop == CGFLOAT_MAX ? CGFLOAT_MAX
        : [container convertPoint:CGPointMake(0.0, footerTop) toView:list.superview].y - CGRectGetMinY(list.frame);
    if (visible <= 0.0 || visible >= CGRectGetHeight(list.bounds) - 0.5) {
        if (objc_getAssociatedObject(list, YTKACEFooterClipAssociation) != nil) {
            objc_setAssociatedObject(list, YTKACEFooterClipAssociation, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            list.layer.mask = nil;
        }
        return;
    }
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        YTKACEInstallInstanceHook(@"YTDialogContainerScrollView", @"setBounds:", (IMP)YTKACEDialogSetBounds,
                                  &OriginalDialogSetBounds);
    });
    objc_setAssociatedObject(list, YTKACEFooterClipAssociation, @(visible), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    YTKACEUpdateFooterClip(list);
}

static void YTKACEFitNativeSheet(UIViewController *sheet) {
    YTKACENarrowNativeSheet(sheet);
    SEL dimmingGetter = NSSelectorFromString(@"dimmingView");
    UIView *dimming = [sheet respondsToSelector:dimmingGetter] ? ((id (*)(id, SEL))objc_msgSend)(sheet, dimmingGetter) : nil;
    if ([dimming isKindOfClass:UIView.class]) dimming.hidden = YES;
    sheet.view.backgroundColor = UIColor.clearColor;
    UIView *panel = YTKACESheetPanel(sheet);
    if (panel == nil) return;
    UIView *painted = objc_getAssociatedObject(panel, YTKACESheetGlassAssociation);
    [painted removeFromSuperview];
    panel.backgroundColor = UIColor.clearColor;
    panel.layer.shadowOpacity = 0.0;
    for (UIGestureRecognizer *recognizer in panel.gestureRecognizers) {
        if ([recognizer isKindOfClass:UIPanGestureRecognizer.class]) recognizer.enabled = NO;
    }
    // Hand YouTube's outer list to the native sheet as its content scroll view: then a pull on
    // the rows bounces the list, which the sheet turns into its own stretch (like any iOS
    // sheet), instead of sliding YouTube's text around inside it. Inner lists stay still.
    UIScrollView *outerScroll = nil;
    NSMutableArray<UIView *> *scrollQueue = [NSMutableArray arrayWithObject:panel];
    NSUInteger scrollVisited = 0;
    while (scrollQueue.count != 0 && scrollVisited < 300) {
        UIView *view = scrollQueue.firstObject;
        [scrollQueue removeObjectAtIndex:0];
        scrollVisited++;
        if ([view isKindOfClass:UIScrollView.class] && ![view isKindOfClass:UITextView.class]) {
            UIScrollView *scroll = (UIScrollView *)view;
            if (scroll.contentSize.width > CGRectGetWidth(scroll.bounds) + 1.0) {
                [scrollQueue addObjectsFromArray:view.subviews];
                continue;  // a sideways scroller (chips): leave it alone
            }
            if (outerScroll == nil) {
                outerScroll = scroll;
                scroll.scrollEnabled = YES;
                scroll.bounces = YES;
                scroll.alwaysBounceVertical = YES;
            } else {
                BOOL overflows = scroll.contentSize.height > CGRectGetHeight(scroll.bounds) + 1.0;
                scroll.scrollEnabled = overflows;
                scroll.bounces = overflows;
            }
        }
        [scrollQueue addObjectsFromArray:view.subviews];
    }
    if (outerScroll != nil && [sheet respondsToSelector:@selector(setContentScrollView:forEdge:)]) {
        [sheet setContentScrollView:outerScroll forEdge:NSDirectionalRectEdgeAll];
    }
    YTKACEClearSheetBackgrounds(panel, panel, nil, 0);
    YTKACEClipListAboveFooter(panel);
    // Every full-width solid fill in YouTube's sheet hides the glass; clear them.
    NSMutableArray<UIView *> *fills = [NSMutableArray arrayWithObject:sheet.view];
    NSUInteger visited = 0;
    while (fills.count != 0 && visited < 400) {
        UIView *view = fills.firstObject;
        [fills removeObjectAtIndex:0];
        visited++;
        if (YTKACEColorIsSolid(view.backgroundColor) &&
            CGRectGetWidth(view.bounds) >= CGRectGetWidth(panel.bounds) * 0.9) {
            id node = nil;
            if ([NSStringFromClass(view.class) hasPrefix:@"_AS"]) {
                @try { node = [view valueForKey:@"asyncdisplaykit_node"]; } @catch (__unused NSException *exception) {}
            }
            if ([node respondsToSelector:@selector(setBackgroundColor:)]) {
                ((void (*)(id, SEL, id))objc_msgSend)(node, @selector(setBackgroundColor:), UIColor.clearColor);
            } else {
                view.backgroundColor = UIColor.clearColor;
            }
        }
        [fills addObjectsFromArray:view.subviews];
    }
    // YouTube's own grabber: the native sheet has one.
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithArray:panel.subviews];
    while (queue.count != 0) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        CGSize size = view.bounds.size;
        if (size.height > 0.0 && size.height <= 6.0 && size.width >= 20.0 && size.width <= 60.0 &&
            view.subviews.count == 0) {
            view.hidden = YES;
            continue;
        }
        if (queue.count < 300) [queue addObjectsFromArray:view.subviews];
    }

    for (UIView *view = panel; view != nil && view != sheet.view.superview; view = view.superview) {
        view.backgroundColor = UIColor.clearColor;
    }
}

// YouTube's content height (its rows).
static CGFloat YTKACENativeSheetHeight(UIViewController *sheet) {
    SEL contentGetter = NSSelectorFromString(@"contentViewController");
    UIViewController *content = [sheet respondsToSelector:contentGetter]
        ? ((id (*)(id, SEL))objc_msgSend)(sheet, contentGetter) : nil;
    // The rows' own height when YouTube's list has laid out: its preferred size can be taller
    // (100pt more on Save to playlist), which showed as a blank band above the rows.
    CGFloat height = 0.0;
    UIScrollView *list = nil;
    SEL listGetter = NSSelectorFromString(@"contentScrollView");
    if ([content respondsToSelector:listGetter]) list = ((id (*)(id, SEL))objc_msgSend)(content, listGetter);
    if ([list isKindOfClass:UIScrollView.class]) height = list.contentSize.height;
    if (height < 1.0) height = content.preferredContentSize.height;
    // YouTube's panel already leaves room for its own grabber (hidden here), where the native one sits.
    return height > 1.0 ? height : 300.0;
}

// iOS adds the home indicator's room below most native sheets, but not below very short ones
// (a one-row sheet came out exactly as tall as asked). YouTube's sheet still keeps that room
// clear inside (its sheetBounds drop the bottom offsets), so the row was cut off. Only when iOS
// left no room, YouTube's sheet keeps none either.
static const void *YTKACEAskedHeightAssociation = &YTKACEAskedHeightAssociation;
static IMP OriginalViewPortBottomOffset;
static IMP OriginalSheetBottomOffset;

static BOOL YTKACESheetHasNoBottomRoom(UIView *container) {
    UIResponder *responder = container;
    while (responder != nil && ![responder isKindOfClass:UIViewController.class]) responder = responder.nextResponder;
    UIViewController *sheet = (UIViewController *)responder;
    if (sheet == nil || objc_getAssociatedObject(sheet, YTKACENativeSheetAssociation) == nil) return NO;
    CGFloat asked = [objc_getAssociatedObject(sheet, YTKACEAskedHeightAssociation) doubleValue];
    CGFloat shown = CGRectGetHeight(sheet.sheetPresentationController.presentedView.bounds);
    return asked > 1.0 && shown > 1.0 && fabs(shown - asked) < 1.0;
}

static CGFloat YTKACEViewPortBottomOffset(UIView *receiver, SEL selector) {
    if (YTKACESheetHasNoBottomRoom(receiver)) return 0.0;
    return OriginalViewPortBottomOffset != NULL ? ((CGFloat (*)(id, SEL))OriginalViewPortBottomOffset)(receiver, selector) : 0.0;
}

static CGFloat YTKACESheetBottomOffset(UIView *receiver, SEL selector) {
    if (YTKACESheetHasNoBottomRoom(receiver)) return 0.0;
    return OriginalSheetBottomOffset != NULL ? ((CGFloat (*)(id, SEL))OriginalSheetBottomOffset)(receiver, selector) : 0.0;
}

// Long lists in YouTube's sheet open part way and extend to full height on a drag. In our
// native sheet that drag is the sheet's own, so YouTube's panel stayed in its part-way spot:
// rows low in the sheet, the rest off screen, nothing to scroll (Save to playlist fills in
// after it opens, so it can grow past this). Tell YouTube it can't extend: it then fits the
// panel to the sheet and scrolls its list.
static IMP OriginalCanExtendSheet;

static BOOL YTKACECanExtendSheet(UIView *receiver, SEL selector) {
    UIResponder *responder = receiver;
    while (responder != nil && ![responder isKindOfClass:UIViewController.class]) responder = responder.nextResponder;
    if (responder != nil && objc_getAssociatedObject(responder, YTKACENativeSheetAssociation) != nil) return NO;
    return OriginalCanExtendSheet != NULL && ((BOOL (*)(id, SEL))OriginalCanExtendSheet)(receiver, selector);
}

static BOOL YTKACEMakeNativeSheet(UIViewController *sheet) {
    // iPhone landscape: iOS makes page sheets full height there, so the sheet is pinned to the
    // bottom edge at YouTube's width instead (like our row sheets): short, and it swipes away.
    CGRect screen = UIScreen.mainScreen.bounds;
    const BOOL phoneLandscape = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone &&
        CGRectGetWidth(screen) > CGRectGetHeight(screen);
    if (@available(iOS 16.0, *)) {
        [sheet loadViewIfNeeded];
        [sheet.view setNeedsLayout];
        [sheet.view layoutIfNeeded];
        if (YTKACESheetPanel(sheet) == nil) {
            YTKACEDebugLog(@"sheetglass", @"kept YouTube's %@: no panel", NSStringFromClass(sheet.class));
            return NO;
        }
        // Long lists (Save to playlist, Auto-translate): YouTube's sheet opens part way and
        // grows to full height as you scroll. A native sheet can't do that, so the rows sat
        // low in a full-height sheet that wouldn't scroll (and lost its glass). Keep YouTube's.
        // In iPhone landscape the sheet stops short of the top and the list scrolls inside it.
        CGFloat rows = YTKACENativeSheetHeight(sheet);
        if (!phoneLandscape && rows > CGRectGetHeight(screen) * 0.6) {
            YTKACEDebugLog(@"sheetglass", @"kept YouTube's %@: rows %.0f over 60%% of %.0f", NSStringFromClass(sheet.class),
                           rows, CGRectGetHeight(screen));
            return NO;
        }
        YTKACEYouTubeSheetWidth(sheet);
        sheet.transitioningDelegate = nil;
        sheet.modalPresentationStyle = UIModalPresentationPageSheet;
        UISheetPresentationController *native = sheet.sheetPresentationController;
        if (native == nil) return NO;
        __weak UIViewController *weakSheet = sheet;
        UISheetPresentationControllerDetent *fit = [UISheetPresentationControllerDetent
            customDetentWithIdentifier:@"ytkace.fit"
                              resolver:^CGFloat(id<UISheetPresentationControllerDetentResolutionContext> context) {
            UIViewController *strong = weakSheet;
            // Past 60% of the screen the list scrolls inside instead (full height drops the glass).
            CGFloat cap = phoneLandscape ? context.maximumDetentValue * 0.82 : CGRectGetHeight(UIScreen.mainScreen.bounds) * 0.6;
            CGFloat asked = MIN(MIN(YTKACENativeSheetHeight(strong), context.maximumDetentValue), cap);
            if (strong != nil) objc_setAssociatedObject(strong, YTKACEAskedHeightAssociation, @(asked), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return asked;
        }];
        native.detents = @[fit];

        native.prefersGrabberVisible = YES;
        if (phoneLandscape) {
            CGFloat screenWidth = CGRectGetWidth(screen);
            CGFloat youtubeWidth = YTKACEYouTubeSheetWidth(sheet);
            UIEdgeInsets safe = sheet.presentingViewController.view.window.safeAreaInsets;
            CGFloat width = youtubeWidth > 1.0 && youtubeWidth < screenWidth * 0.9 ? youtubeWidth : 400.0;
            width = MIN(width, screenWidth - 2.0 * MAX(safe.left, safe.right));
            native.prefersEdgeAttachedInCompactHeight = YES;
            native.widthFollowsPreferredContentSizeWhenEdgeAttached = YES;
            sheet.preferredContentSize = CGSizeMake(width, rows);
            objc_setAssociatedObject(sheet, YTKACESheetWidthAssociation, @(width), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        // iOS 26 shrinks small floating sheets on iPhone (to 0.96), so YouTube's rows came out
        // smaller than its own sheet's; keep the glass sheet at full size.
        SEL noShrink = NSSelectorFromString(@"_setDisableSolariumInsets:");
        if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone && [native respondsToSelector:noShrink]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(native, noShrink, YES);
        }
        // On iPad keep the narrower sheet width instead of the page's (too wide in landscape).
        // Runtime calls: the CI SDK predates these APIs.
        SEL pageSizing = NSSelectorFromString(@"setPrefersPageSizing:");
        if ([native respondsToSelector:pageSizing]) ((void (*)(id, SEL, BOOL))objc_msgSend)(native, pageSizing, NO);
        // Let the sheet's own glass show through YouTube's panel.
        sheet.view.backgroundColor = UIColor.clearColor;
        objc_setAssociatedObject(sheet, YTKACENativeSheetAssociation, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        // Some sheets load first (Share shows a spinner): grow the sheet when YouTube's content arrives.
        __block CGFloat lastHeight = YTKACENativeSheetHeight(sheet);
        for (NSUInteger step = 1; step <= 25; step++) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(step * 0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                UIViewController *strong = weakSheet;
                if (strong == nil || strong.view.window == nil || strong.isBeingDismissed) return;
                CGFloat height = YTKACENativeSheetHeight(strong);
                if (fabs(height - lastHeight) < 1.0) return;
                lastHeight = height;
                UISheetPresentationController *presentation = strong.sheetPresentationController;
                [presentation animateChanges:^{ [presentation invalidateDetents]; }];
            });
        }
        return YES;
    }
    return NO;
}

static void YTKACEApplySheetGlass(UIViewController *controller) {
    if (!YTKACESheetGlassEnabled() || !controller.isViewLoaded) return;
    if (YTKACEIsNativeSheet(controller)) {
        YTKACEFitNativeSheet(controller);
        return;
    }
    UIView *sheet = YTKACEFindViewOfClass(controller.view, @"YTDraggableView");
    if (sheet == nil) {
        sheet = YTKACEFindViewOfClass(controller.view, @"YTContextualWrapView");
        if (sheet != nil) {
            YTKACEClearShadows(sheet, controller.view.window);
            for (UIView *current = sheet; current != nil; current = current.superview) {
                SEL shadow = NSSelectorFromString(@"shadowLayer");
                if ([NSStringFromClass(current.class) isEqualToString:@"YTContextualSheetView"] &&
                    [current respondsToSelector:shadow]) {
                    CALayer *layer = ((id (*)(id, SEL))objc_msgSend)(current, shadow);
                    layer.shadowOpacity = 0.0;
                    layer.shadowPath = NULL;
                    current.layer.shadowOpacity = 0.0;
                    break;
                }
            }
        }
    }
    if (sheet == nil || CGRectIsEmpty(sheet.bounds)) return;
    YTKACEApplyPanelGlass(sheet, 24.0);
    YTKACEClearSheetFooter(sheet);
    // With glass on, YouTube lays out its contextual card (iPad speed) with extra space at the bottom.
    // Move it back to where it sits with glass off and trim the glass to the same size.
    if ([NSStringFromClass(sheet.class) isEqualToString:@"YTContextualWrapView"]) {
        UIView *dialog = YTKACEFindViewOfClass(sheet, @"YTDialogContainerScrollView");
        UIView *inner = YTKACEFindViewOfClass(sheet, @"YTMinimumWidthDialogView");
        CGFloat extra = dialog != nil && inner != nil ? CGRectGetHeight(dialog.bounds) - CGRectGetHeight(inner.bounds) - 16.0 : 0.0;
        if (extra > 1.0 && extra < 40.0) {
            UIView *glass = objc_getAssociatedObject(sheet, YTKACESheetGlassAssociation);
            CGRect frame = sheet.bounds;
            frame.size.height -= extra;
            glass.frame = frame;
            UIView *card = sheet.superview;
            if ([NSStringFromClass(card.class) isEqualToString:@"YTContextualSheetView"]) {
                card.transform = CGAffineTransformMakeTranslation(0.0, floor(extra / 2.0));
            }
        }
    }
}

static void YTKACEApplyPanelGlass(UIView *sheet, CGFloat fallbackRadius) {
    UIVisualEffectView *glass = objc_getAssociatedObject(sheet, YTKACESheetGlassAssociation);
    if (glass == nil) {
        glass = [[UIVisualEffectView alloc] initWithEffect:YTKACESheetGlassEffect()];
        glass.userInteractionEnabled = NO;
        glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        glass.layer.cornerCurve = kCACornerCurveContinuous;
        objc_setAssociatedObject(sheet, YTKACESheetGlassAssociation, glass, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (glass.superview != sheet) [sheet insertSubview:glass atIndex:0];
    else if (sheet.subviews.firstObject != glass) [sheet sendSubviewToBack:glass];
    glass.frame = sheet.bounds;
    CGFloat radius = sheet.layer.cornerRadius > 0.0 ? sheet.layer.cornerRadius : fallbackRadius;
    glass.layer.cornerRadius = radius;
    glass.layer.maskedCorners = sheet.layer.cornerRadius > 0.0 ? sheet.layer.maskedCorners
        : (kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner);
    sheet.backgroundColor = UIColor.clearColor;
    YTKACEClearSheetBackgrounds(sheet, sheet, glass, 0);
}

static void YTKACEApplySheetGlassLater(UIViewController *controller) {
    __weak UIViewController *weakController = controller;
    for (NSNumber *delay in @[@0.05, @0.15, @0.3, @0.5, @0.8, @1.2]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            UIViewController *strong = weakController;
            if (strong == nil || strong.view.window == nil) return;
            YTKACEApplySheetGlass(strong);
        });
    }
}

static void YTKACESheetLayout(UIViewController *receiver, SEL selector) {
    if (OriginalSheetLayout != NULL) ((void (*)(id, SEL))OriginalSheetLayout)(receiver, selector);
    if (!YTKACESheetGlassEnabled()) return;
    __weak UIViewController *weakController = receiver;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *controller = weakController;
        if (controller != nil) YTKACEApplySheetGlass(controller);
    });
}

static void YTKACESheetWillAppear(UIViewController *receiver, SEL selector, BOOL animated) {
    if (OriginalSheetWillAppear != NULL) ((void (*)(id, SEL, BOOL))OriginalSheetWillAppear)(receiver, selector, animated);
    if (!YTKACESheetGlassEnabled()) return;
    [receiver.view layoutIfNeeded];
    YTKACEApplySheetGlass(receiver);
}

static void YTKACEApplyModalGlass(UIView *modal) {
    if (!YTKACESheetGlassEnabled() || modal.window == nil) return;
    UIView *dialog = nil;
    @try { dialog = [modal valueForKey:@"_dialogView"]; } @catch (__unused NSException *exception) {}
    if (![dialog isKindOfClass:UIView.class] || CGRectIsEmpty(dialog.bounds)) return;
    YTKACEClearShadows(dialog, modal.superview);
    dialog.layer.shadowOpacity = 0.0;
    YTKACEApplyPanelGlass(dialog, 28.0);
    UIVisualEffectView *glass = objc_getAssociatedObject(dialog, YTKACESheetGlassAssociation);
    glass.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner |
        kCALayerMinXMaxYCorner | kCALayerMaxXMaxYCorner;
    if (dialog.layer.cornerRadius < 12.0) {
        dialog.layer.cornerRadius = 28.0;
        dialog.layer.cornerCurve = kCACornerCurveContinuous;
    }
    dialog.clipsToBounds = YES;
}

static IMP OriginalAlertLayout;
static IMP OriginalAlertReveal;
static IMP OriginalYTAlertLayout;
static IMP OriginalReportLayout;
static IMP OriginalReportReveal;
static IMP OriginalContextualBegin;
static IMP OriginalContextualContainerLayout;

static void YTKACEAlertLayout(UIView *receiver, SEL selector) {
    if (OriginalAlertLayout != NULL) ((void (*)(id, SEL))OriginalAlertLayout)(receiver, selector);
    YTKACEApplyModalGlass(receiver);
}

static void YTKACEAlertReveal(UIView *receiver, SEL selector) {
    if (OriginalAlertReveal != NULL) ((void (*)(id, SEL))OriginalAlertReveal)(receiver, selector);
    YTKACEApplyModalGlass(receiver);
}

static void YTKACEYTAlertLayout(UIView *receiver, SEL selector) {
    if (OriginalYTAlertLayout != NULL) ((void (*)(id, SEL))OriginalYTAlertLayout)(receiver, selector);
    YTKACEApplyModalGlass(receiver);
}

static void YTKACEReportLayout(UIView *receiver, SEL selector) {
    if (OriginalReportLayout != NULL) ((void (*)(id, SEL))OriginalReportLayout)(receiver, selector);
    YTKACEApplyModalGlass(receiver);
}

static void YTKACEReportReveal(UIView *receiver, SEL selector) {
    if (OriginalReportReveal != NULL) ((void (*)(id, SEL))OriginalReportReveal)(receiver, selector);
    YTKACEApplyModalGlass(receiver);
}

static void YTKACEContextualBegin(UIPresentationController *receiver, SEL selector) {
    if (OriginalContextualBegin != NULL) ((void (*)(id, SEL))OriginalContextualBegin)(receiver, selector);
    UIViewController *presented = receiver.presentedViewController;
    [presented.view layoutIfNeeded];
    YTKACEApplySheetGlass(presented);
}

static void YTKACEContextualContainerLayout(UIPresentationController *receiver, SEL selector) {
    if (OriginalContextualContainerLayout != NULL) {
        ((void (*)(id, SEL))OriginalContextualContainerLayout)(receiver, selector);
    }
    YTKACEApplySheetGlass(receiver.presentedViewController);
}

static void YTKACEModalShow(UIView *receiver, SEL selector) {
    if (OriginalModalShow != NULL) ((void (*)(id, SEL))OriginalModalShow)(receiver, selector);
    YTKACEApplyModalGlass(receiver);
}

static void YTKACEModalReposition(UIView *receiver, SEL selector) {
    if (OriginalModalReposition != NULL) ((void (*)(id, SEL))OriginalModalReposition)(receiver, selector);
    YTKACEApplyModalGlass(receiver);
}

static void YTKACESheetAppear(UIViewController *receiver, SEL selector, BOOL animated) {
    if (OriginalSheetAppear != NULL) ((void (*)(id, SEL, BOOL))OriginalSheetAppear)(receiver, selector, animated);
    YTKACEApplySheetGlass(receiver);
    YTKACEApplySheetGlassLater(receiver);
}

static void YTKACEContextualAppear(UIViewController *receiver, SEL selector, BOOL animated) {
    if (OriginalContextualAppear != NULL) ((void (*)(id, SEL, BOOL))OriginalContextualAppear)(receiver, selector, animated);
    YTKACEApplySheetGlass(receiver);
    YTKACEApplySheetGlassLater(receiver);
}

static void YTKACEContextualWillAppear(UIViewController *receiver, SEL selector, BOOL animated) {
    if (OriginalContextualWillAppear != NULL) {
        ((void (*)(id, SEL, BOOL))OriginalContextualWillAppear)(receiver, selector, animated);
    }
    [receiver.view layoutIfNeeded];
    YTKACEApplySheetGlass(receiver);
}

static void YTKACEContextualLayout(UIViewController *receiver, SEL selector) {
    if (OriginalContextualLayout != NULL) ((void (*)(id, SEL))OriginalContextualLayout)(receiver, selector);
    if (!YTKACESheetGlassEnabled()) return;
    __weak UIViewController *weakController = receiver;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *controller = weakController;
        if (controller != nil) YTKACEApplySheetGlass(controller);
    });
}

__attribute__((constructor)) static void YTKACEInstallGlassSheets(void) {
    if (!YTKACELiquidGlassAvailable()) return;
    YTKACEInstallInstanceHook(@"YTBottomSheetController", @"viewWillLayoutSubviews",
                              (IMP)YTKACESheetLayout, &OriginalSheetLayout);
    YTKACEInstallInstanceHook(@"YTBottomSheetController", @"viewDidAppear:",
                              (IMP)YTKACESheetAppear, &OriginalSheetAppear);
    YTKACEInstallInstanceHook(@"YTBottomSheetController", @"viewWillAppear:",
                              (IMP)YTKACESheetWillAppear, &OriginalSheetWillAppear);
    YTKACEInstallInstanceHook(@"GOOAlertView", @"layoutSubviews",
                              (IMP)YTKACEAlertLayout, &OriginalAlertLayout);
    YTKACEInstallInstanceHook(@"GOOAlertView", @"revealDialog",
                              (IMP)YTKACEAlertReveal, &OriginalAlertReveal);
    YTKACEInstallInstanceHook(@"YTAlertView", @"layoutSubviews",
                              (IMP)YTKACEYTAlertLayout, &OriginalYTAlertLayout);
    YTKACEInstallInstanceHook(@"YTReportFormModalAlertView", @"layoutSubviews",
                              (IMP)YTKACEReportLayout, &OriginalReportLayout);
    YTKACEInstallInstanceHook(@"YTReportFormModalAlertView", @"revealDialog",
                              (IMP)YTKACEReportReveal, &OriginalReportReveal);
    YTKACEInstallInstanceHook(@"YTContextualSheetPresentationController", @"presentationTransitionWillBegin",
                              (IMP)YTKACEContextualBegin, &OriginalContextualBegin);
    YTKACEInstallInstanceHook(@"YTContextualSheetPresentationController", @"containerViewDidLayoutSubviews",
                              (IMP)YTKACEContextualContainerLayout, &OriginalContextualContainerLayout);
    YTKACEInstallInstanceHook(@"GOOModalView", @"show",
                              (IMP)YTKACEModalShow, &OriginalModalShow);
    YTKACEInstallInstanceHook(@"GOOModalView", @"reposition",
                              (IMP)YTKACEModalReposition, &OriginalModalReposition);
    YTKACEInstallInstanceHook(@"YTContextualSheetViewController", @"viewDidAppear:",
                              (IMP)YTKACEContextualAppear, &OriginalContextualAppear);
    YTKACEInstallInstanceHook(@"YTContextualSheetViewController", @"viewWillAppear:",
                              (IMP)YTKACEContextualWillAppear, &OriginalContextualWillAppear);
    YTKACEInstallInstanceHook(@"YTContextualSheetViewController", @"viewWillLayoutSubviews",
                              (IMP)YTKACEContextualLayout, &OriginalContextualLayout);
}

#pragma mark - Native menus for YouTube's ⋯

// With glass menus on, YouTube's ⋯ menus open as a real iOS menu from the button: the
// system's morph, stretch and drag-to-select. The rows are YouTube's own actions, so each
// one runs YouTube's handler. Menus with anything that isn't a plain row keep YouTube's card.


// iOS's menu rows are a fixed height (shorter on iPad). While our menu is up, its row
// spacing is stretched so rows are as tall as YouTube's.
static CGFloat YTKACEMenuRowTarget;
// iOS scales row spacing by title size; undo that when we shrink the title.
static CGFloat YTKACEMenuSpacingScale = 1.0;
static IMP OriginalMenuMaxHeight;
static CGFloat YTKACEMenuMaxHeight(id r, SEL s) {
    CGFloat value = ((CGFloat (*)(id, SEL))OriginalMenuMaxHeight)(r, s);
    return YTKACEMenuRowTarget > 0.0 ? MAX(value, 2000.0) : value;
}
static IMP OriginalTopToBaseline, OriginalBaselineToBottom, OriginalTopToBaselineSub, OriginalBaselineToBottomSub;

static CGFloat YTKACEMenuRowExtra(id metrics, IMP top, IMP bottom, SEL topSel, SEL bottomSel) {
    if (YTKACEMenuRowTarget < 1.0) return 0.0;
    CGFloat natural = ((CGFloat (*)(id, SEL))top)(metrics, topSel) + ((CGFloat (*)(id, SEL))bottom)(metrics, bottomSel);
    return MAX(0.0, YTKACEMenuRowTarget - natural) * 0.5;
}

static CGFloat YTKACETopToBaseline(id r, SEL s) {
    return (YTKACEMenuRowTarget > 0.0 ? YTKACEMenuSpacingScale : 1.0) * (((CGFloat (*)(id, SEL))OriginalTopToBaseline)(r, s) +
        YTKACEMenuRowExtra(r, OriginalTopToBaseline, OriginalBaselineToBottom,
                           NSSelectorFromString(@"itemTopToFirstBaseline"), NSSelectorFromString(@"itemLastBaselineToBottom")));
}
static CGFloat YTKACEBaselineToBottom(id r, SEL s) {
    return (YTKACEMenuRowTarget > 0.0 ? YTKACEMenuSpacingScale : 1.0) * (((CGFloat (*)(id, SEL))OriginalBaselineToBottom)(r, s) +
        YTKACEMenuRowExtra(r, OriginalTopToBaseline, OriginalBaselineToBottom,
                           NSSelectorFromString(@"itemTopToFirstBaseline"), NSSelectorFromString(@"itemLastBaselineToBottom")));
}
static CGFloat YTKACETopToBaselineSub(id r, SEL s) {
    return (YTKACEMenuRowTarget > 0.0 ? YTKACEMenuSpacingScale : 1.0) * (((CGFloat (*)(id, SEL))OriginalTopToBaselineSub)(r, s) +
        YTKACEMenuRowExtra(r, OriginalTopToBaseline, OriginalBaselineToBottom,
                           NSSelectorFromString(@"itemTopToFirstBaseline"), NSSelectorFromString(@"itemLastBaselineToBottom")));
}
static CGFloat YTKACEBaselineToBottomSub(id r, SEL s) {
    return (YTKACEMenuRowTarget > 0.0 ? YTKACEMenuSpacingScale : 1.0) * (((CGFloat (*)(id, SEL))OriginalBaselineToBottomSub)(r, s) +
        YTKACEMenuRowExtra(r, OriginalTopToBaseline, OriginalBaselineToBottom,
                           NSSelectorFromString(@"itemTopToFirstBaseline"), NSSelectorFromString(@"itemLastBaselineToBottom")));
}

// YouTube's row text is a little smaller than iOS's menu text; use its font while our menu is up.
static UIFont *YTKACEMenuTitleFont;
static IMP OriginalMenuTitleFont;
static UIFont *YTKACEMenuTitleFontGetter(id r, SEL s) {
    UIFont *font = ((UIFont * (*)(id, SEL))OriginalMenuTitleFont)(r, s);
    // Keep iOS's font (it carries the text style iOS scales by); only take YouTube's size.
    if (YTKACEMenuRowTarget > 0.0 && YTKACEMenuTitleFont != nil && YTKACEMenuTitleFont.pointSize < font.pointSize) {
        return [font fontWithSize:YTKACEMenuTitleFont.pointSize];
    }
    return font;
}

static UIFont *YTKACERowFont(UIView *row) {
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:row];
    while (queue.count != 0) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if ([view isKindOfClass:UILabel.class] && !view.hidden && ((UILabel *)view).text.length != 0) return ((UILabel *)view).font;
        [queue addObjectsFromArray:view.subviews];
    }
    return nil;
}

static NSUInteger YTKACEPresentCount;
// The card a row was just picked from: its anchor and when.
static __weak UIView *YTKACEPickedSource;
static CFTimeInterval YTKACEPickTime;
static const void *YTKACENativeCardAssociation = &YTKACENativeCardAssociation;
static __weak UIView *YTKACELastMenuSource;

@interface YTKACENativeMenuButton : UIButton
@property(nonatomic, strong) UIViewController *card;
@property(nonatomic, weak) UIView *source;
@property(nonatomic) BOOL shown;
@property(nonatomic) BOOL picked;
@property(nonatomic, copy) void (^pendingPick)(void);
@property(nonatomic) NSUInteger presentCountAtPick;
@property(nonatomic) CGFloat menuWidth;
@end

static BOOL YTKACEPresentNativeMenuForSheet(UIViewController *sheet, UIView *source);
static void YTKACEShowYouTubeCard(UIViewController *card);

@implementation YTKACENativeMenuButton
- (id)_contextMenuInteraction:(UIContextMenuInteraction *)interaction styleForMenuWithConfiguration:(id)configuration {
    struct objc_super parent = {self, UIButton.class};
    id style = ((id (*)(struct objc_super *, SEL, id, id))objc_msgSendSuper)(&parent, _cmd, interaction, configuration);
    SEL internalWidth = NSSelectorFromString(@"set_internalPreferredMenuWidth:");
    // YouTube's card width (setPreferredMenuWidth: itself is limited to Apple's apps).
    if ([style respondsToSelector:internalWidth]) {
        ((void (*)(id, SEL, CGFloat))objc_msgSend)(style, internalWidth, MAX(MAX(self.menuWidth, CGRectGetWidth(self.bounds)), 200.0));
    }
    return style;
}
- (void)contextMenuInteraction:(UIContextMenuInteraction *)interaction
    willDisplayMenuForConfiguration:(UIContextMenuConfiguration *)configuration
                           animator:(id<UIContextMenuInteractionAnimating>)animator {
    [super contextMenuInteraction:interaction willDisplayMenuForConfiguration:configuration animator:animator];
    self.shown = YES;
}
- (void)contextMenuInteraction:(UIContextMenuInteraction *)interaction
       willEndForConfiguration:(UIContextMenuConfiguration *)configuration
                      animator:(id<UIContextMenuInteractionAnimating>)animator {
    [super contextMenuInteraction:interaction willEndForConfiguration:configuration animator:animator];
    __weak YTKACENativeMenuButton *weakSelf = self;
    YTKACEMenuRowTarget = 0.0;
    if (!self.picked && self.pendingPick == nil) {
        UIViewController *card = self.card;
        if (card.presentingViewController != nil && !card.isBeingDismissed) {
            [card dismissViewControllerAnimated:NO completion:nil];
        }
    }
    void (^remove)(void) = ^{
        // Closed without a pick: YouTube's hidden card goes away too.
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACENativeMenuButton *button = weakSelf;
            UIViewController *card = button.card;
            // The pick runs once the menu is gone: YouTube's row may present a new page from
            // its card, which can't happen while the menu is still on top of it.
            if (button.pendingPick != nil) {
                void (^pick)(void) = button.pendingPick;
                button.pendingPick = nil;
                button.presentCountAtPick = YTKACEPresentCount;
                pick();
                // Give YouTube a moment to open whatever the row opens.
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    YTKACENativeMenuButton *again = weakSelf;
                    UIViewController *card = again.card;
                    if (again != nil && card.presentingViewController != nil) {
                        if (again.presentCountAtPick != YTKACEPresentCount) {
                            if (!card.isBeingDismissed) [card dismissViewControllerAnimated:NO completion:nil];
                        } else if (!card.isBeingDismissed) {
                            [card.view setNeedsLayout];
                            [card.view layoutIfNeeded];
                            if (!YTKACEPresentNativeMenuForSheet(card, again.source)) YTKACEShowYouTubeCard(card);
                        }
                    }
                    again.card = nil;
                    [again removeFromSuperview];
                });
                return;
            }
            if (button != nil && card.presentingViewController != nil) {
                if (!button.picked) {
                    [card dismissViewControllerAnimated:NO completion:nil];
                } else if (button.presentCountAtPick != YTKACEPresentCount) {
                    // The pick opened a new page of its own (Quality); the hidden card is done.
                    if (!card.isBeingDismissed) [card dismissViewControllerAnimated:NO completion:nil];
                } else if (!card.isBeingDismissed) {
                    // The pick opened another page inside YouTube's card (Playback speed):
                    // show it as a menu too, or show YouTube's card if it isn't a list.
                    UIView *source = button.source;
                    [card.view setNeedsLayout];
                    [card.view layoutIfNeeded];
                    if (!YTKACEPresentNativeMenuForSheet(card, source)) YTKACEShowYouTubeCard(card);
                }
            }
            button.card = nil;
            [button removeFromSuperview];
        });
    };
    if (animator != nil) [animator addCompletion:remove];
    else remove();
}
@end

// Full-colour row images for our own sheets, by row title. YouTube turns a sheet's icons into
// templates before we read them, so these go around it (the App Icon picker's icons).
static NSDictionary<NSString *, UIImage *> *YTKACESheetRowImages;
static CFAbsoluteTime YTKACESheetRowImagesSetAt;

void YTKACESetSheetRowImages(NSDictionary<NSString *, UIImage *> *images) {
    YTKACESheetRowImages = [images copy];
    YTKACESheetRowImagesSetAt = CFAbsoluteTimeGetCurrent();
}

UIImage *YTKACESheetRowImage(NSString *title) {
    if (title.length == 0 || YTKACESheetRowImages.count == 0) return nil;
    // Only for the sheet they were set for: it builds within a moment of being shown.
    if (CFAbsoluteTimeGetCurrent() - YTKACESheetRowImagesSetAt > 3.0) return nil;
    return YTKACESheetRowImages[title];
}

static UIImage *YTKACEMenuIcon(UIImage *icon) {
    if (![icon isKindOfClass:UIImage.class] || icon.size.width <= 0.0 || icon.size.height <= 0.0) return nil;
    // Images marked full-colour (e.g. the App Icon picker's icons) keep their colours, a little bigger.
    const BOOL original = icon.renderingMode == UIImageRenderingModeAlwaysOriginal;
    const CGFloat side = original ? 28.0 : 22.0;
    CGFloat scale = MIN(side / icon.size.width, side / icon.size.height);
    CGSize size = CGSizeMake(icon.size.width * scale, icon.size.height * scale);
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
    UIImage *drawn = [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *context) {
        [icon drawInRect:CGRectMake(0.0, 0.0, size.width, size.height)];
    }];
    return [drawn imageWithRenderingMode:original ? UIImageRenderingModeAlwaysOriginal : UIImageRenderingModeAlwaysTemplate];
}

// YouTube's ⋯ menu still builds its card as usual (so every row and label is exactly
// YouTube's, in any language). Right before the card would show, its rows are read and
// shown as a native menu instead; picking one presses YouTube's own row.
static __weak UIView *YTKACENativeMenuSource;
static CFAbsoluteTime YTKACENativeMenuRequested;
static IMP OriginalPresentController;

// YouTube may present its card a moment after asking for the menu, so a request stays
// good for a short while instead of ending when the call returns.
void YTKACEPrepareNativeMenu(UIView *source) {
    if (source == nil || !YTKACESheetGlassEnabled()) return;
    YTKACENativeMenuSource = source;
    YTKACENativeMenuRequested = CFAbsoluteTimeGetCurrent();
}

static BOOL YTKACENativeMenuPending(void) {
    return YTKACENativeMenuSource != nil && CFAbsoluteTimeGetCurrent() - YTKACENativeMenuRequested < 1.5;
}

static void YTKACECollectButtonRows(UIView *view, NSMutableArray<UIButton *> *rows) {
    static Class rowClass, elementsRowClass, subtitledClass, dialogActionClass;
    if (dialogActionClass == Nil) dialogActionClass = NSClassFromString(@"GOODialogActionMDCButton");
    if (rowClass == Nil) rowClass = NSClassFromString(@"YTMenuItemMDCButton");
    if (elementsRowClass == Nil) elementsRowClass = NSClassFromString(@"YTMenuItemElementsMDCButton");
    if (subtitledClass == Nil) subtitledClass = NSClassFromString(@"YTSubtitledDialogActionButton");
    for (UIView *subview in view.subviews) {
        if ((rowClass != Nil && [subview isKindOfClass:rowClass]) ||
            (elementsRowClass != Nil && [subview isKindOfClass:elementsRowClass]) ||
            (subtitledClass != Nil && [subview isKindOfClass:subtitledClass]) ||
            (dialogActionClass != Nil && [subview isKindOfClass:dialogActionClass])) {
            if (!subview.hidden && subview.alpha > 0.01) [rows addObject:(UIButton *)subview];
            continue;
        }
        YTKACECollectButtonRows(subview, rows);
    }
}

// Lists built only from Texture cells (Audio Track): a run of 3+ row-height cells in one container.
static BOOL YTKACEIsCellRow(UIView *view) {
    CGSize size = view.bounds.size;
    // Plain Texture cells (Audio Track), or Texture rows wrapped in YTSpacerButton (iPad fullscreen ⋯).
    NSString *name = NSStringFromClass(view.class);
    // Wrapped rows can be taller (a title plus a line of description, like live chat's filter).
    BOOL wrapped = [name isEqualToString:@"YTSpacerButton"];
    return !view.hidden && view.alpha > 0.01 && size.height >= 30.0 && size.height <= (wrapped ? 110.0 : 64.0) &&
        size.width >= 200.0 && ([name isEqualToString:@"_ASDisplayView"] || wrapped);
}

static void YTKACECollectCellRows(UIView *root, NSMutableArray<UIButton *> *rows) {
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    NSUInteger visited = 0;
    while (queue.count != 0 && visited < 600) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        visited++;
        NSMutableArray<UIView *> *cells = [NSMutableArray array];
        BOOL wrapped = NO;
        for (UIView *subview in view.subviews) {
            if (!YTKACEIsCellRow(subview)) continue;
            [cells addObject:subview];
            if ([NSStringFromClass(subview.class) isEqualToString:@"YTSpacerButton"]) wrapped = YES;
        }
        // Wrapped rows are always menu rows (even just Report); bare cells need a run of 3.
        if (cells.count >= 3 || (wrapped && cells.count >= 1)) {
            // Audio Track has a small wrapped row (Edit your preferred languages) next to one tall
            // wrapper with every track in it: take the tracks too.
            for (UIView *subview in view.subviews) {
                if (wrapped && CGRectGetHeight(subview.bounds) > 110.0 &&
                    [NSStringFromClass(subview.class) isEqualToString:@"YTSpacerButton"]) YTKACECollectCellRows(subview, rows);
            }
            [rows addObjectsFromArray:(NSArray *)cells];
            return;
        }
        [queue addObjectsFromArray:view.subviews];
    }
}

static BOOL YTKACEAllowCellRows;

// Top to bottom, as YouTube shows them. Cancel goes last: in a list that scrolls (Quality in
// landscape) the rows further down sit below YouTube's Cancel, which stays at the bottom.
static void YTKACESortMenuRows(NSMutableArray<UIButton *> *rows) {
    [rows sortUsingComparator:^NSComparisonResult(UIButton *a, UIButton *b) {
        CGFloat ay = [a convertPoint:CGPointZero toView:nil].y, by = [b convertPoint:CGPointZero toView:nil].y;
        return ay < by ? NSOrderedAscending : (ay > by ? NSOrderedDescending : NSOrderedSame);
    }];
    static Class cancelClass;
    if (cancelClass == Nil) cancelClass = NSClassFromString(@"GOODialogActionMDCButton");
    if (cancelClass == Nil) return;
    NSMutableArray<UIButton *> *cancels = [NSMutableArray array];
    for (UIButton *row in rows) if ([row isMemberOfClass:cancelClass]) [cancels addObject:row];
    if (cancels.count == 0 || cancels.count == rows.count) return;
    [rows removeObjectsInArray:cancels];
    [rows addObjectsFromArray:cancels];
}

static void YTKACECollectMenuRows(UIView *view, NSMutableArray<UIButton *> *rows) {
    YTKACECollectButtonRows(view, rows);
    if (!YTKACEAllowCellRows) return;
    // The fullscreen ⋯ card mixes YTKACE's moved buttons with YouTube's own wrapped rows: keep both.
    NSMutableArray<UIButton *> *cells = [NSMutableArray array];
    YTKACECollectCellRows(view, cells);
    // Read before the loop, which adds to rows: otherwise only the first bare cell gets in.
    const BOOL onlyCells = rows.count == 0;
    for (UIButton *cell in cells) {
        BOOL inside = NO;
        for (UIButton *row in rows) {
            if ([cell isDescendantOfView:row] || [row isDescendantOfView:cell]) { inside = YES; break; }
        }
        if (!inside && (onlyCells || [NSStringFromClass(cell.class) isEqualToString:@"YTSpacerButton"])) [rows addObject:cell];
    }
}

static id YTKACENodeForView(UIView *view) {
    if (![NSStringFromClass(view.class) hasPrefix:@"_AS"]) return nil;
    id node = nil;
    @try { node = [view valueForKey:@"asyncdisplaykit_node"]; } @catch (__unused NSException *exception) {}
    return node;
}

// While reading a row: how many icons it has (a second one is YouTube's chevron) and its title font.
static NSUInteger YTKACEReadImageCount;
static UIFont *YTKACEReadTitleFont;
static UIColor *YTKACEReadTitleColor;

static __weak id YTKACEReadSwitchNode;
static __weak id YTKACEReadTitleNode;
static __weak id YTKACEReadIconNode;
// A row with a photo (an account): the photo is nil until it has loaded.
static BOOL YTKACEReadHasPhoto;
static UIImage *YTKACEReadPhoto;

// A picture loaded from the web (an account's photo), not one of YouTube's icons.
static NSURL *YTKACEPhotoURL(id node) {
    SEL urlSel = NSSelectorFromString(@"URL");
    NSURL *url = [node respondsToSelector:urlSel] ? ((id (*)(id, SEL))objc_msgSend)(node, urlSel) : nil;
    return [url isKindOfClass:NSURL.class] && [url.scheme.lowercaseString hasPrefix:@"http"] ? url : nil;
}

// The photo as YouTube shows it: in its own colours, in a circle (tinting it like an icon turns
// it into a solid square). Kept once drawn, so the next menu doesn't wait for it to load again;
// nil until it has loaded once.
static UIImage *YTKACEAccountPhoto(NSURL *url, UIImage *image) {
    static NSCache<NSURL *, UIImage *> *photos;
    if (photos == nil) photos = [NSCache new];
    if (![image isKindOfClass:UIImage.class] || image.size.width <= 0.0 || image.size.height <= 0.0) return [photos objectForKey:url];
    const CGFloat side = 28.0;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)];
    UIImage *round = [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *context) {
        CGRect frame = CGRectMake(0.0, 0.0, side, side);
        [[UIBezierPath bezierPathWithOvalInRect:frame] addClip];
        // Fill the circle without squashing a picture that isn't square.
        CGFloat scale = MAX(side / image.size.width, side / image.size.height);
        CGSize size = CGSizeMake(image.size.width * scale, image.size.height * scale);
        [image drawInRect:CGRectMake((side - size.width) * 0.5, (side - size.height) * 0.5, size.width, size.height)];
    }];
    round = [round imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    [photos setObject:round forKey:url];
    return round;
}

static void YTKACEReadNode(id node, NSMutableArray<NSString *> *texts, UIImage **icon, NSInteger depth) {
    if (node == nil || depth > 12) return;
    if ([NSStringFromClass([node class]) isEqualToString:@"ELMAnimatedVectorNode"]) YTKACEReadSwitchNode = node;
    SEL hidden = NSSelectorFromString(@"isHidden");
    if ([node respondsToSelector:hidden] && ((BOOL (*)(id, SEL))objc_msgSend)(node, hidden)) return;
    if ([node respondsToSelector:@selector(attributedText)]) {
        id attributed = ((id (*)(id, SEL))objc_msgSend)(node, @selector(attributedText));
        NSString *text = [attributed isKindOfClass:NSAttributedString.class] ? [(NSAttributedString *)attributed string] : nil;
        text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (text.length != 0 && ![texts containsObject:text]) {
            if (texts.count == 0) YTKACEReadTitleNode = node;
            if (texts.count == 0 && [(NSAttributedString *)attributed length] != 0) {
                id font = [(NSAttributedString *)attributed attribute:NSFontAttributeName atIndex:0 effectiveRange:NULL];
                if ([font isKindOfClass:UIFont.class]) YTKACEReadTitleFont = font;
                id color = [(NSAttributedString *)attributed attribute:NSForegroundColorAttributeName atIndex:0 effectiveRange:NULL];
                if ([color isKindOfClass:UIColor.class]) YTKACEReadTitleColor = color;
            }
            [texts addObject:text];
        }
    }
    if ([node respondsToSelector:@selector(image)]) {
        id image = ((id (*)(id, SEL))objc_msgSend)(node, @selector(image));
        NSURL *photoURL = YTKACEPhotoURL(node);
        if (photoURL != nil) {
            YTKACEReadHasPhoto = YES;
            // Texture hands back its placeholder until the photo loads: don't keep that as the photo.
            SEL placeholder = NSSelectorFromString(@"defaultImage");
            if (image != nil && [node respondsToSelector:placeholder] &&
                image == ((id (*)(id, SEL))objc_msgSend)(node, placeholder)) image = nil;
            if ([image isKindOfClass:UIImage.class]) YTKACEReadImageCount++;
            if (YTKACEReadPhoto == nil) {
                YTKACEReadPhoto = YTKACEAccountPhoto(photoURL, image);
                YTKACEReadIconNode = node;
            }
        } else if ([image isKindOfClass:UIImage.class] && [(UIImage *)image size].width <= 40.0) {
            YTKACEReadImageCount++;
            if (*icon == nil) {
                *icon = image;
                if (!YTKACEReadHasPhoto) YTKACEReadIconNode = node;
            }
        }
    }
    SEL subnodes = NSSelectorFromString(@"subnodes");
    if (![node respondsToSelector:subnodes]) return;
    for (id child in ((id (*)(id, SEL))objc_msgSend)(node, subnodes)) YTKACEReadNode(child, texts, icon, depth + 1);
}

// YouTube's More rows (Loop video, Ambient mode) carry an animated switch. Its on/off state
// isn't exposed, so read it from how it's drawn: an on switch is a bright track, an off one
// dark. Returns -1 when the row has no switch.
// YouTube's More rows (Loop video, Ambient mode) draw their switch as an animation, not a
// real control; take a picture of it, the way YouTube shows it, to put on our row.
static UIImage *YTKACESwitchImageOfNode(id node) {
    if (node == nil || ![node respondsToSelector:@selector(layer)]) return nil;
    CALayer *layer = ((CALayer * (*)(id, SEL))objc_msgSend)(node, @selector(layer));
    CGSize size = layer.bounds.size;
    if (size.width < 10.0 || size.height < 5.0) return nil;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [layer renderInContext:context.CGContext];
    }];
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

// A row's texts (title first, then e.g. the current value) and its icon, from YouTube's
// Texture row (its text and icons are layer-only nodes, so the node tree is walked).
static void YTKACEReadMenuRow(UIButton *row, NSMutableArray<NSString *> *texts, UIImage **icon) {
    YTKACEReadHasPhoto = NO;
    YTKACEReadPhoto = nil;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:row];
    NSUInteger visited = 0;
    while (queue.count != 0 && visited < 60) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        visited++;
        id node = YTKACENodeForView(view);
        if (node != nil) {
            YTKACEReadNode(node, texts, icon, 0);
            return;
        }
        [queue addObjectsFromArray:view.subviews];
    }
}

static BOOL YTKACERowPhotoLoading(UIButton *row) {
    UIImage *icon = nil;
    YTKACEReadMenuRow(row, [NSMutableArray array], &icon);
    return YTKACEReadHasPhoto && YTKACEReadPhoto == nil;
}

static BOOL YTKACERunRowTap(UIView *view) {
    for (UIGestureRecognizer *recognizer in view.gestureRecognizers) {
        if (![recognizer isKindOfClass:UITapGestureRecognizer.class] || !recognizer.enabled) continue;
        NSArray *targets = nil;
        @try { targets = [recognizer valueForKey:@"_targets"]; } @catch (__unused NSException *exception) {}
        for (id entry in targets) {
            id target = nil;
            @try { target = [entry valueForKey:@"_target"]; } @catch (__unused NSException *exception) {}
            Ivar ivar = class_getInstanceVariable([entry class], "_action");
            SEL action = ivar != NULL ? *(SEL *)((uint8_t *)(__bridge void *)entry + ivar_getOffset(ivar)) : NULL;
            if (target == nil || action == NULL || ![target respondsToSelector:action] ||
                [NSStringFromClass([target class]) hasPrefix:@"_UI"]) continue;
            ((void (*)(id, SEL, id))objc_msgSend)(target, action, recognizer);
            return YES;
        }
    }
    for (UIView *subview in view.subviews) {
        if (YTKACERunRowTap(subview)) return YES;
    }
    return NO;
}

// YouTube's sheet keeps a YTActionSheetAction per row. Most hold an empty placeholder block
// (the row really runs from its Texture tap), but some carry a real handler, which is where
// YouTube's classic pages (Playback speed with YTKACE's faster speeds) open from.
static BOOL YTKACERowHasRealHandler(UIViewController *card, NSUInteger index) {
    NSArray *actions = nil;
    @try {
        id sheetController = [card valueForKey:@"delegate"];
        id value = [sheetController valueForKey:@"actions"];
        if ([value isKindOfClass:NSArray.class]) actions = value;
    } @catch (__unused NSException *exception) {}
    if (index >= actions.count) return NO;
    id action = actions[index];
    Ivar ivar = class_getInstanceVariable([action class], "_handler");
    id handler = ivar != NULL ? object_getIvar(action, ivar) : nil;
    return handler != nil && ![NSStringFromClass([handler class]) containsString:@"Global"];
}

static void YTKACEPressMenuRow(UIButton *row) {
    // Texture rows run from their node's tap handler; plain rows from touch up inside.
    BOOL ran = YTKACERunRowTap(row);
    if (![row isKindOfClass:UIButton.class]) {
        return;
    }
    NSMutableString *acts = [NSMutableString string];
    for (id target in row.allTargets) {
        for (UIControlEvents e = 1; e && e <= (1 << 8); e <<= 1) {
            NSArray *names = [row actionsForTarget:target forControlEvent:e];
            if (names.count) [acts appendFormat:@" %@:%lu=%@", NSStringFromClass([target class]), (unsigned long)e, [names componentsJoinedByString:@","]];
        }
    }
    if (!ran) [row sendActionsForControlEvents:UIControlEventTouchUpInside];
}

// sheet: YouTube's card, presented and hidden; its frame decides where the menu goes.
// "Title            Value ›" in one line, like YouTube's settings rows.
static NSAttributedString *YTKACETrailingTitle(NSString *title, NSString *value, UIFont *font, CGFloat width,
                                               UIImage *trailingImage) {
    // YouTube's title font (medium), and the system's secondary gray for the value and chevron,
    // so they read right in light and dark mode.
    UIFont *titleFont = font ?: [UIFont systemFontOfSize:16.0 weight:UIFontWeightMedium];
    UIFont *valueFont = [UIFont systemFontOfSize:titleFont.pointSize];
    UIColor *valueColor = UIColor.secondaryLabelColor;
    NSMutableParagraphStyle *paragraph = [NSMutableParagraphStyle new];
    // Right-to-left languages (Hebrew, Arabic) mirror the line: the value goes to the left end, so
    // the tab that lines it up is mirrored too.
    const BOOL rtl = UIApplication.sharedApplication.userInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    paragraph.baseWritingDirection = rtl ? NSWritingDirectionRightToLeft : NSWritingDirectionLeftToRight;
    paragraph.tabStops = @[[[NSTextTab alloc] initWithTextAlignment:rtl ? NSTextAlignmentLeft : NSTextAlignmentRight
                                                           location:width options:@{}]];
    paragraph.lineBreakMode = NSLineBreakByTruncatingTail;
    NSMutableAttributedString *result = [[NSMutableAttributedString alloc] initWithString:title ?: @""
        attributes:@{NSFontAttributeName: titleFont, NSParagraphStyleAttributeName: paragraph}];
    NSDictionary *valueAttributes = @{NSFontAttributeName: valueFont, NSParagraphStyleAttributeName: paragraph,
                                      NSForegroundColorAttributeName: valueColor};
    [result appendAttributedString:[[NSAttributedString alloc] initWithString:@"\t" attributes:valueAttributes]];
    if (value.length != 0) {
        // Leave a gap after the title and room for the chevron; cut long values short.
        CGFloat titleWidth = ceil([title ?: @"" sizeWithAttributes:@{NSFontAttributeName: titleFont}].width);
        CGFloat room = width - titleWidth - 24.0 - titleFont.pointSize;
        NSString *shown = value;
        while (shown.length > 1 && [[shown stringByAppendingString:@" "] sizeWithAttributes:@{NSFontAttributeName: valueFont}].width > room) {
            shown = [[shown substringToIndex:shown.length - 2] stringByAppendingString:@"…"];
            if ([shown hasSuffix:@"……"]) shown = [shown substringToIndex:shown.length - 1];
        }
        // Isolated (FSI…PDI) so a value mixing directions ("הגדרה מתקדמת (720p)") keeps its own order.
        NSString *isolated = [NSString stringWithFormat:@"\u2068%@\u2069 ", shown];
        [result appendAttributedString:[[NSAttributedString alloc] initWithString:isolated attributes:valueAttributes]];
    }
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:titleFont.pointSize * 0.8
                                                                                         weight:UIImageSymbolWeightSemibold];
    UIImage *chevron = trailingImage ?: [[UIImage systemImageNamed:rtl ? @"chevron.left" : @"chevron.right" withConfiguration:config]
        imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    if (chevron != nil) {
        NSTextAttachment *attachment = [NSTextAttachment textAttachmentWithImage:chevron];
        if (trailingImage != nil) {
            // Sit the switch on the text's middle.
            CGFloat y = (titleFont.capHeight - trailingImage.size.height) * 0.5;
            attachment.bounds = CGRectMake(0, y, trailingImage.size.width, trailingImage.size.height);
        }
        NSMutableAttributedString *mark = [[NSAttributedString attributedStringWithAttachment:attachment] mutableCopy];
        [mark addAttributes:@{NSParagraphStyleAttributeName: paragraph, NSForegroundColorAttributeName: valueColor}
                      range:NSMakeRange(0, mark.length)];
        [result appendAttributedString:mark];
    }
    return result;
}

static const void *YTKACEActionPickAssociation = &YTKACEActionPickAssociation;
static const void *YTKACEActionIconAssociation = &YTKACEActionIconAssociation;
static const void *YTKACEActionTextsAssociation = &YTKACEActionTextsAssociation;
static const void *YTKACEActionSwitchAssociation = &YTKACEActionSwitchAssociation;
static const void *YTKACEActionTrailingAssociation = &YTKACEActionTrailingAssociation;
static const void *YTKACEActionHeightAssociation = &YTKACEActionHeightAssociation;
static const void *YTKACEActionTrailingImageAssociation = &YTKACEActionTrailingImageAssociation;
static const void *YTKACEActionHighlightAssociation = &YTKACEActionHighlightAssociation;
static const void *YTKACEActionKindAssociation = &YTKACEActionKindAssociation;

// YouTube's rows as menu actions: titles, values, icons, checks, switches. Picking one presses
// the live row in YouTube's (hidden) card or sheet.
// Where YouTube draws something in a row, in window points (Texture nodes are layer-only).
static CGFloat YTKACELayerWindowX(CALayer *layer, UIView *row, BOOL center) {
    UIWindow *window = row.window;
    if (layer == nil || window == nil) return -1.0;
    CGRect r = [layer convertRect:layer.bounds toLayer:window.layer];
    // Measured from YouTube's sheet's own left edge, so it holds for any sheet width/position.
    CGRect container = window.bounds;
    for (UIView *view = row; view != nil; view = view.superview) {
        if ([NSStringFromClass(view.class) isEqualToString:@"YTSheetContainerView"]) {
            container = [view convertRect:view.bounds toView:nil];
            break;
        }
    }
    // Right-to-left: measured from the right edge, so it maps onto leading constraints.
    if (row.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft) {
        return CGRectGetMaxX(container) - (center ? CGRectGetMidX(r) : CGRectGetMaxX(r));
    }
    return (center ? CGRectGetMidX(r) : CGRectGetMinX(r)) - CGRectGetMinX(container);
}

static CGFloat YTKACESheetRightGap(UIView *view, UIView *edge) {
    if (view.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft) {
        // Right-to-left: the trailing gap is on the left.
        CGFloat left = CGRectGetMinX([view convertRect:view.bounds toView:nil]);
        if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone &&
            CGRectGetHeight(UIScreen.mainScreen.bounds) > CGRectGetWidth(UIScreen.mainScreen.bounds)) return left;
        return left - CGRectGetMinX([edge convertRect:edge.bounds toView:nil]);
    }
    CGFloat right = CGRectGetMaxX([view convertRect:view.bounds toView:nil]);
    // iPhone: our sheet spans the screen, so measure from the screen's edge.
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone &&
        CGRectGetHeight(UIScreen.mainScreen.bounds) > CGRectGetWidth(UIScreen.mainScreen.bounds)) {
        return CGRectGetWidth(UIScreen.mainScreen.bounds) - right;
    }
    // iPad: from YouTube's sheet's right edge (its rows can be narrower than the sheet).
    return CGRectGetMaxX([edge convertRect:edge.bounds toView:nil]) - right;
}

static const void *YTKACEActionIconXAssociation = &YTKACEActionIconXAssociation;
static const void *YTKACEActionTitleXAssociation = &YTKACEActionTitleXAssociation;
static const void *YTKACEActionFontAssociation = &YTKACEActionFontAssociation;
static const void *YTKACEActionTrailingGapAssociation = &YTKACEActionTrailingGapAssociation;
static const void *YTKACEActionDividerAssociation = &YTKACEActionDividerAssociation;
static const void *YTKACEActionDimAssociation = &YTKACEActionDimAssociation;

// A wrapped row YouTube draws lighter than the rest: the current choice (comments' Top / Newest).
static BOOL YTKACERowLit(UIView *row) {
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:row];
    NSUInteger visited = 0;
    while (queue.count != 0 && visited < 40) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        visited++;
        CGFloat white = 0.0, alpha = 0.0;
        if (view.backgroundColor != nil) [view.backgroundColor getWhite:&white alpha:&alpha];
        else if (view.layer.backgroundColor != NULL) alpha = CGColorGetAlpha(view.layer.backgroundColor);
        if (alpha > 0.05 &&
            CGRectGetWidth(view.bounds) >= CGRectGetWidth(row.bounds) * 0.8 &&
            CGRectGetHeight(view.bounds) >= CGRectGetHeight(row.bounds) * 0.6) return YES;
        [queue addObjectsFromArray:view.subviews];
    }
    return NO;
}

static const void *YTKACEActionLitAssociation = &YTKACEActionLitAssociation;

static NSArray<UIAction *> *YTKACEMenuActionsForRows(UIViewController *sheet, NSArray<UIButton *> *rows,
                                                      CGFloat menuTextWidth, void (^willPick)(void)) {
    NSMutableArray<UIAction *> *elements = [NSMutableArray array];
    // Picker rows (Quality) all carry an image; the current one's (the check) is the odd one out.
    NSCountedSet *rowImages = [NSCountedSet set];
    static Class subtitledRowClass;
    if (subtitledRowClass == Nil) subtitledRowClass = NSClassFromString(@"YTSubtitledDialogActionButton");
    NSUInteger subtitledRows = 0, subtitledWithImage = 0;
    for (UIButton *row in rows) {
        // Only picker rows: Cancel's own icon would make the check impossible to spot.
        if (subtitledRowClass != Nil && [row isKindOfClass:subtitledRowClass] && row.currentTitle.length != 0) {
            subtitledRows++;
            if (row.currentImage != nil) subtitledWithImage++;
        }
        if (subtitledRowClass != Nil && [row isKindOfClass:subtitledRowClass] && row.currentImage != nil) {
            [rowImages addObject:row.currentImage];
        }
    }
    // Rows with a second line that all carry an image (our Playback Speed "1x", Delete playlist) show it
    // as their icon. A picker's image is only its check (sleep timer) or a check among blanks (Quality).
    const BOOL subtitledIcons = subtitledRows > 0 && subtitledWithImage == subtitledRows &&
        !(rowImages.count == 2 && rows.count > 2);
    // The title label's width in iOS's menu (its leading icon column and trailing margin taken off).
    __weak UIViewController *weakCard = sheet;
    NSUInteger rowIndex = 0;
    CGFloat dividerBefore = 0.0;  // YouTube splits groups with a short empty row (More page).
    // Exactly one lighter wrapped row marks YouTube's current choice; ours gets the same highlight.
    NSMutableArray<UIButton *> *litRows = [NSMutableArray array];
    for (UIButton *row in rows) {
        NSString *rowKind = NSStringFromClass(row.class);
        if (([rowKind isEqualToString:@"YTSpacerButton"] || [rowKind isEqualToString:@"YTSubtitledDialogActionButton"]) &&
            YTKACERowLit(row)) [litRows addObject:row];
    }
    UIButton *litRow = litRows.count == 1 && rows.count > 1 ? litRows.firstObject : nil;
    for (UIButton *row in rows) {
        const NSUInteger index = rowIndex++;
        NSMutableArray<NSString *> *texts = [NSMutableArray array];
        UIImage *image = nil;
        BOOL checked = NO;
        BOOL trailing = NO;
        UIImage *switchImage = nil;
        UIImage *trailingImage = nil;
        CGFloat trailingGap = -1.0;
        // iPad's sheet has a container; iPhone's spans the window.
        UIView *sheetEdge = YTKACEFindViewOfClass(sheet.view, @"YTSheetContainerView");
        if (sheetEdge == nil) {
            sheetEdge = row;
            while (sheetEdge.superview != nil) sheetEdge = sheetEdge.superview;
        }
        UIColor *highlight = nil;
        UIFont *rowFont = nil;
        // Cleared for every kind of row, so none picks up the last read row's font or dimming.
        YTKACEReadImageCount = 0;
        YTKACEReadTitleFont = nil;
        YTKACEReadTitleColor = nil;
        YTKACEReadSwitchNode = nil;
        YTKACEReadTitleNode = nil;
        YTKACEReadIconNode = nil;
        if ([NSStringFromClass(row.class) isEqualToString:@"YTSubtitledDialogActionButton"] && row.currentTitle.length != 0) {
            // Picker rows (Quality): a title, maybe a subtitle, and a check on the current one.
            [texts addObject:row.currentTitle];
            NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithArray:row.subviews];
            while (queue.count != 0) {
                UIView *subview = queue.firstObject;
                [queue removeObjectAtIndex:0];
                if (subview.hidden || subview.alpha <= 0.01) continue;
                if ([subview isKindOfClass:UILabel.class] && subview != row.titleLabel &&
                    ((UILabel *)subview).text.length != 0 && ![texts containsObject:((UILabel *)subview).text]) {
                    [texts addObject:((UILabel *)subview).text];
                }
                [queue addObjectsFromArray:subview.subviews];
            }
            checked = rows.count > 2 && row.currentImage != nil && [rowImages countForObject:row.currentImage] == 1 &&
                rowImages.count == 2;
            if (subtitledIcons && !checked) image = row.currentImage ?: row.imageView.image;
            // Some picker rows (YTKACE's sleep timer) mark the current one with a lighter row and a
            // check on the right instead.
            for (UIView *subview in row.subviews) {
                if (subview != row.imageView && [subview isKindOfClass:UIImageView.class] && !subview.hidden &&
                    ((UIImageView *)subview).image != nil && CGRectGetMinX(subview.frame) > CGRectGetWidth(row.bounds) * 0.5) {
                    trailingImage = ((UIImageView *)subview).image;
                    trailingGap = YTKACESheetRightGap(subview, sheetEdge);
                }
            }
            CGFloat highlightAlpha = 0.0;
            [row.backgroundColor getWhite:NULL alpha:&highlightAlpha];
            if (highlightAlpha > 0.01) highlight = row.backgroundColor;
        } else if (([NSStringFromClass(row.class) isEqualToString:@"YTMenuItemMDCButton"] ||
                    [NSStringFromClass(row.class) isEqualToString:@"GOODialogActionMDCButton"]) && row.currentTitle.length != 0) {
            [texts addObject:row.currentTitle];
            image = row.currentImage ?: row.imageView.image;
            // A second icon on the right (the download sheet's chevrons).
            for (UIView *subview in row.subviews) {
                if (subview != row.imageView && [subview isKindOfClass:UIImageView.class] && ((UIImageView *)subview).image != nil &&
                    CGRectGetMinX(subview.frame) > CGRectGetWidth(row.bounds) * 0.5) {
                    trailingImage = ((UIImageView *)subview).image;
                    trailingGap = YTKACESheetRightGap(subview, sheetEdge);
                }
            }
        } else {
            YTKACEReadMenuRow(row, texts, &image);
            // YouTube's settings rows: title on the left, the current value and a chevron on the right.
            if (![row isKindOfClass:UIButton.class]) {
                // Cell lists: only the current choice carries an icon (its check); a photo isn't one.
                checked = image != nil;
                image = nil;
            } else {
                switchImage = YTKACESwitchImageOfNode(YTKACEReadSwitchNode);
                // A second text is a value on the right (with a chevron, on a one-line row), or a line of
                // description under the title (a taller row with just its icon, like live chat's filter).
                BOOL describedRow = texts.count > 1 && YTKACEReadImageCount <= 1 && CGRectGetHeight(row.bounds) >= 56.0;
                if (switchImage != nil || (texts.count > 1 && !describedRow) || YTKACEReadImageCount > 1) trailing = YES;
                // An account: its photo is the icon, and its other icon (the current account's check)
                // goes on the right. Without its photo it would pass for a section header below.
                if (YTKACEReadHasPhoto) {
                    trailingImage = YTKACEMenuIcon(image);
                    if (trailingImage != nil) trailing = YES;
                    image = YTKACEReadPhoto ?: [UIImage systemImageNamed:@"person.crop.circle"];
                }
                rowFont = YTKACEReadTitleFont;
            }
        }
        // A row YouTube keeps hidden (e.g. Audio Track on videos with one track) has no text.
        if (texts.count == 0) {
            CGFloat gapHeight = CGRectGetHeight(row.bounds);
            if (gapHeight >= 2.0 && gapHeight < 20.0) dividerBefore = gapHeight;
            continue;
        }
        UIColor *titleColor = [row isKindOfClass:UIButton.class] && image != nil ? YTKACEReadTitleColor : nil;
        void (^handler)(UIAction *) = ^(__unused UIAction *action) {
            if (willPick != nil) willPick();
            void (^pickNow)(void) = ^{
            // YouTube rebuilds its row buttons after the card first draws, so find the row
            // again in the live card.
            UIViewController *card = weakCard;
            NSMutableArray<UIButton *> *live = [NSMutableArray array];
            YTKACEAllowCellRows = YES;
            YTKACECollectMenuRows(card.view, live);
            YTKACEAllowCellRows = NO;
            YTKACESortMenuRows(live);
            SEL sourceGetter = NSSelectorFromString(@"sourceView");
            YTKACEPickedSource = [card respondsToSelector:sourceGetter] ? ((id (*)(id, SEL))objc_msgSend)(card, sourceGetter) : nil;
            YTKACEPickTime = CACurrentMediaTime();
            if (index < live.count) {
                UIButton *liveRow = live[index];
                // A YTSpacerButton only wraps a Texture row; its own touch does nothing, so tap the row.
                BOOL wrapper = [NSStringFromClass(liveRow.class) isEqualToString:@"YTSpacerButton"];
                if (!wrapper && [liveRow isKindOfClass:UIButton.class] && YTKACERowHasRealHandler(card, index)) {
                    [liveRow sendActionsForControlEvents:UIControlEventTouchUpInside];
                } else {
                    YTKACEPressMenuRow(liveRow);
                }
            }
            };
            pickNow();
        };
        UIImage *colored = YTKACESheetRowImage(texts.firstObject);
        if (colored != nil) image = colored;
        UIAction *item = [UIAction actionWithTitle:texts.firstObject image:YTKACEMenuIcon(image) identifier:nil
                                           handler:handler];
        objc_setAssociatedObject(item, YTKACEActionPickAssociation, handler, OBJC_ASSOCIATION_COPY_NONATOMIC);
        objc_setAssociatedObject(item, YTKACEActionIconAssociation, image, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(item, YTKACEActionTextsAssociation, texts, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(item, YTKACEActionHeightAssociation, @(CGRectGetHeight(row.bounds)), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(item, YTKACEActionKindAssociation, NSStringFromClass(row.class), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        CGFloat iconX = -1.0, titleX = -1.0;
        if ([row isKindOfClass:UIButton.class] && (row.currentTitle.length != 0)) {
            if (row.imageView.image != nil) iconX = YTKACELayerWindowX(row.imageView.layer, row, YES);
            titleX = YTKACELayerWindowX(row.titleLabel.layer, row, NO);
        } else {
            id titleNode = YTKACEReadTitleNode, iconNode = YTKACEReadIconNode;
            if ([iconNode respondsToSelector:@selector(layer)]) iconX = YTKACELayerWindowX(((CALayer * (*)(id, SEL))objc_msgSend)(iconNode, @selector(layer)), row, YES);
            if ([titleNode respondsToSelector:@selector(layer)]) titleX = YTKACELayerWindowX(((CALayer * (*)(id, SEL))objc_msgSend)(titleNode, @selector(layer)), row, NO);
        }
        UIFont *titleFont = rowFont;
        if (titleFont == nil && [row isKindOfClass:UIButton.class]) titleFont = row.titleLabel.font;
        if (titleFont == nil) titleFont = YTKACEReadTitleFont;
        if (titleFont != nil) objc_setAssociatedObject(item, YTKACEActionFontAssociation, titleFont, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (dividerBefore > 0.0) objc_setAssociatedObject(item, YTKACEActionDividerAssociation, @(dividerBefore), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        dividerBefore = 0.0;
        // A grayed-out row (Stable volume when it can't be used): keep YouTube's dimming.
        // A title's strength is how far it stands from the background: white in dark mode,
        // black in light mode, so a normal light-mode title isn't taken for a dimmed one.
        CGFloat titleWhite = 1.0, titleAlpha = 1.0;
        UIColor *shownColor = titleColor ?: YTKACEReadTitleColor;
        if (shownColor != nil && [shownColor getWhite:&titleWhite alpha:&titleAlpha]) {
            BOOL light = row.traitCollection.userInterfaceStyle == UIUserInterfaceStyleLight;
            CGFloat strength = (light ? 1.0 - titleWhite : titleWhite) * titleAlpha;
            if (strength < 0.7) {
                objc_setAssociatedObject(item, YTKACEActionDimAssociation, @(MAX(0.3, strength)), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
        if (iconX >= 0.0) objc_setAssociatedObject(item, YTKACEActionIconXAssociation, @(iconX), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (titleX >= 0.0) objc_setAssociatedObject(item, YTKACEActionTitleXAssociation, @(titleX), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (highlight != nil) objc_setAssociatedObject(item, YTKACEActionHighlightAssociation, highlight, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (trailingImage != nil) objc_setAssociatedObject(item, YTKACEActionTrailingImageAssociation, trailingImage, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (trailingGap >= 0.0) objc_setAssociatedObject(item, YTKACEActionTrailingGapAssociation, @(trailingGap), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (switchImage != nil) objc_setAssociatedObject(item, YTKACEActionSwitchAssociation, switchImage, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (trailing) objc_setAssociatedObject(item, YTKACEActionTrailingAssociation, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        SEL setAttributed = NSSelectorFromString(@"setAttributedTitle:");
        // YouTube's grayed-out rows (Captions on a video without any) stay gray: title and icon.
        const BOOL dimmed = objc_getAssociatedObject(item, YTKACEActionDimAssociation) != nil;
        NSMutableAttributedString *shownTitle = nil;
        if (trailing && [item respondsToSelector:setAttributed]) {
            shownTitle = [YTKACETrailingTitle(texts.firstObject, texts.count > 1 ? texts[1] : nil, rowFont, menuTextWidth,
                                              switchImage ?: trailingImage) mutableCopy];
        } else if (texts.count > 1) {
            item.subtitle = texts[1];
        } else if (titleFont != nil && texts.count == 1 && [item respondsToSelector:setAttributed]) {
            // A plain row (Lock screen) in YouTube's font too, like the rows with a value.
            // In the language's direction: right-to-left titles stay right-aligned like the others.
            NSMutableParagraphStyle *plainParagraph = [NSMutableParagraphStyle new];
            const BOOL rtl = UIApplication.sharedApplication.userInterfaceLayoutDirection ==
                UIUserInterfaceLayoutDirectionRightToLeft;
            plainParagraph.baseWritingDirection = rtl ? NSWritingDirectionRightToLeft : NSWritingDirectionLeftToRight;
            plainParagraph.alignment = NSTextAlignmentNatural;
            shownTitle = [[NSMutableAttributedString alloc] initWithString:texts.firstObject
                attributes:@{NSFontAttributeName: titleFont, NSParagraphStyleAttributeName: plainParagraph}];
        }
        if (shownTitle != nil) {
            if (dimmed) {
                [shownTitle addAttribute:NSForegroundColorAttributeName value:UIColor.secondaryLabelColor
                                   range:NSMakeRange(0, MIN(shownTitle.length, texts.firstObject.length))];
            }
            ((void (*)(id, SEL, id))objc_msgSend)(item, setAttributed, shownTitle);
        }
        if (dimmed && item.image != nil) {
            item.image = [item.image imageWithTintColor:UIColor.secondaryLabelColor renderingMode:UIImageRenderingModeAlwaysOriginal];
        }
        if (checked) item.state = UIMenuElementStateOn;
        if (row == litRow) objc_setAssociatedObject(item, YTKACEActionLitAssociation, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [elements addObject:item];
    }
    return elements;
}

// A header's texts, splitting one string where its styling changes (live chat: "@name" then the message).
static void YTKACEReadHeaderTexts(id node, NSMutableArray<NSString *> *texts, NSInteger depth) {
    if (node == nil || depth > 12) return;
    if ([node respondsToSelector:@selector(attributedText)]) {
        id attributed = ((id (*)(id, SEL))objc_msgSend)(node, @selector(attributedText));
        if ([attributed isKindOfClass:NSAttributedString.class] && [(NSAttributedString *)attributed length] != 0) {
            NSAttributedString *string = attributed;
            __block NSMutableArray<NSString *> *parts = [NSMutableArray array];
            __block id lastFont = nil, lastColor = nil;
            [string enumerateAttributesInRange:NSMakeRange(0, string.length) options:0
                                    usingBlock:^(NSDictionary *attributes, NSRange range, __unused BOOL *stop) {
                NSString *piece = [string.string substringWithRange:range];
                id font = attributes[NSFontAttributeName], color = attributes[NSForegroundColorAttributeName];
                BOOL same = parts.count != 0 && [font isEqual:lastFont] && [color isEqual:lastColor];
                if (same) parts[parts.count - 1] = [parts.lastObject stringByAppendingString:piece];
                else [parts addObject:piece];
                lastFont = font;
                lastColor = color;
            }];
            for (NSString *part in parts) {
                NSString *trimmed = [part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
                if (trimmed.length != 0 && ![texts containsObject:trimmed]) [texts addObject:trimmed];
            }
        }
    }
    SEL subnodes = NSSelectorFromString(@"subnodes");
    if (![node respondsToSelector:subnodes]) return;
    for (id child in ((id (*)(id, SEL))objc_msgSend)(node, subnodes)) YTKACEReadHeaderTexts(child, texts, depth + 1);
}

static BOOL YTKACEPresentNativeMenuForSheet(UIViewController *sheet, UIView *source) {
    // YouTube can take the source off screen while the card's rows load; iOS crashes on a menu
    // from a button that isn't in a window.
    UIWindow *window = source.window;
    // The card as drawn (the controller's view has padding around it).
    UIView *drawn = YTKACEFindViewOfClass(sheet.view, @"YTContextualWrapView") ?: sheet.view;
    CGRect card = sheet.view.window != nil ? [drawn convertRect:drawn.bounds toView:nil] : CGRectNull;
    if (window == nil || CGRectIsEmpty(card)) return NO;
    NSMutableArray<UIButton *> *rows = [NSMutableArray array];
    YTKACECollectMenuRows(sheet.view, rows);
    if (rows.count == 0) return NO;
    YTKACESortMenuRows(rows);
    YTKACENativeMenuButton *button = [YTKACENativeMenuButton buttonWithType:UIButtonTypeCustom];
    __weak YTKACENativeMenuButton *weakButton = button;
    const CGFloat menuTextWidth = CGRectGetWidth(card) - 62.0 - 36.0;
    NSArray<UIMenuElement *> *elements = YTKACEMenuActionsForRows(sheet, rows, menuTextWidth, ^{
        weakButton.picked = YES;
        weakButton.presentCountAtPick = YTKACEPresentCount;
    });
    // iOS hangs a menu under its button, so the (invisible) button is a strip along the
    // top of YouTube's card; iOS draws the menu 8pt above the button's bottom.
    // Line our first row up with YouTube's (iOS puts 8pt above the first row).
    CGFloat firstRowTop = [rows.firstObject convertRect:rows.firstObject.bounds toView:nil].origin.y;
    // YouTube's card first lays out with 24pt padding, then settles to 16pt (8pt lower).
    CGFloat lastRowBottom = CGRectGetMaxY([rows.lastObject convertRect:rows.lastObject.bounds toView:nil]);
    CGFloat settle = (CGRectGetHeight(card) - (lastRowBottom - firstRowTop) - 32.0) * 0.5;
    if (settle > 0.5 && settle < 12.0) firstRowTop += settle;
    CGFloat menuTop = firstRowTop > CGRectGetMinY(card) ? firstRowTop - 8.0 : CGRectGetMinY(card);
    CGRect strip = CGRectMake(CGRectGetMinX(card), menuTop, CGRectGetWidth(card), 8.0);
    // No room under the strip (a card near the bottom, like iPad fullscreen ⋯): iOS would open the
    // menu upward from the strip. Put the strip at the card's bottom instead so the menu ends there.
    CGFloat menuHeight = (lastRowBottom - firstRowTop) + 16.0;
    CGFloat roomBelow = CGRectGetMaxY(window.bounds) - window.safeAreaInsets.bottom - 60.0;
    // iOS also opens a menu upward when its anchor sits in the lower half of the screen.
    BOOL lowerHalf = CGRectGetMidY(strip) > CGRectGetMidY(window.bounds);
    if (menuTop + menuHeight > roomBelow || lowerHalf) {
        strip.origin.y = MIN(lastRowBottom, CGRectGetMaxY(card)) - CGRectGetHeight(strip);
    }
    // A source inside a glass view (the channel page's search + ⋯ capsule): iOS hides the glass
    // around the menu's button while the menu is open and for a moment after it closes, so the
    // button goes on a large view above it and the capsule stays on screen.
    UIView *menuHost = source;
    for (UIView *view = source; view != nil && view != window; view = view.superview) {
        NSString *name = NSStringFromClass(view.class);
        if (([view isKindOfClass:UIVisualEffectView.class] || [name containsString:@"Glass"]) && view.superview != nil) {
            menuHost = view.superview;
        }
    }
    if (menuHost != source) {
        while (menuHost.superview != nil && menuHost.superview != window && CGRectGetHeight(menuHost.bounds) < 300.0) {
            menuHost = menuHost.superview;
        }
    }
    button.frame = [window convertRect:strip toView:menuHost];
    // Keep YouTube's row order even when iOS opens the menu upward.
    if (@available(iOS 16.0, *)) button.preferredMenuElementOrder = UIContextMenuConfigurationElementOrderFixed;
    if (elements.count == 0) return NO;
    // Rows with no icon in a list of rows with icons are YouTube's section headers (live chat's
    // "Message" / "Author"): show them as titled sections, like YouTube's grouped list.
    BOOL anyIcon = NO;
    for (UIMenuElement *element in elements) anyIcon |= element.image != nil;
    NSMutableArray<UIMenuElement *> *grouped = [NSMutableArray array];
    NSMutableArray<UIMenuElement *> *section = nil;
    NSString *sectionTitle = nil;
    BOOL hasHeaders = NO;
    for (UIMenuElement *element in elements) {
        NSString *kind = objc_getAssociatedObject(element, YTKACEActionKindAssociation);
        BOOL header = anyIcon && element.image == nil && element.subtitle.length == 0 &&
            [kind isEqualToString:@"YTSpacerButton"];
        if (header) {
            if (section.count != 0) {
                [grouped addObject:[UIMenu menuWithTitle:sectionTitle ?: @"" image:nil identifier:nil
                                                 options:UIMenuOptionsDisplayInline children:section]];
            }
            section = [NSMutableArray array];
            sectionTitle = element.title;
            hasHeaders = YES;
            continue;
        }
        if (section != nil) [section addObject:element];
        else [grouped addObject:element];
    }
    if (section.count != 0) {
        [grouped addObject:[UIMenu menuWithTitle:sectionTitle ?: @"" image:nil identifier:nil
                                         options:UIMenuOptionsDisplayInline children:section]];
    }
    // A grouped list starts with what it's about (live chat: the message); use it as the title.
    NSString *menuTitle = @"";
    // A card with its own title (live chat's "Chat filter") or grouped rows starts with what it's about.
    if (hasHeaders || YTKACEFindViewOfClass(drawn, @"YTActionSheetHeaderView") != nil) {
        NSMutableArray<NSString *> *above = [NSMutableArray array];
        NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:drawn];
        while (queue.count != 0) {
            UIView *view = queue.firstObject;
            [queue removeObjectAtIndex:0];
            CGRect frame = [view convertRect:view.bounds toView:nil];
            if (CGRectGetMinY(frame) >= firstRowTop - 1.0) continue;
            id node = YTKACENodeForView(view);
            if ([node respondsToSelector:@selector(attributedText)] && CGRectGetMaxY(frame) <= firstRowTop + 1.0) {
                id text = ((id (*)(id, SEL))objc_msgSend)(node, @selector(attributedText));
                NSString *string = [text isKindOfClass:NSAttributedString.class] ? [[(NSAttributedString *)text string]
                    stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : nil;
                if (string.length != 0 && ![above containsObject:string]) [above addObject:string];
            }
            [queue addObjectsFromArray:view.subviews];
        }
        // Texture often draws text without a view of its own: read the header's node tree too.
        UIView *headerView = YTKACEFindViewOfClass(drawn, @"YTActionSheetHeaderView");
        if (headerView != nil) {
            NSMutableArray<NSString *> *headerTexts = [NSMutableArray array];
            NSMutableArray<UIView *> *headerQueue = [NSMutableArray arrayWithObject:headerView];
            while (headerQueue.count != 0) {
                UIView *view = headerQueue.firstObject;
                [headerQueue removeObjectAtIndex:0];
                id node = YTKACENodeForView(view);
                if (node != nil) { YTKACEReadHeaderTexts(node, headerTexts, 0); continue; }
                [headerQueue addObjectsFromArray:view.subviews];
            }
            if (headerTexts.count != 0) [above setArray:headerTexts];
        }
        menuTitle = [above componentsJoinedByString:@"  "];
    }
    UIMenu *menu = [UIMenu menuWithTitle:menuTitle children:grouped];
    Class preferencesClass = NSClassFromString(@"UIMenuDisplayPreferences");
    SEL setPreferences = NSSelectorFromString(@"setDisplayPreferences:");
    if (preferencesClass != Nil && [menu respondsToSelector:setPreferences]) {
        id preferences = [preferencesClass new];
        SEL setLines = NSSelectorFromString(@"setMaximumNumberOfTitleLines:");
        if ([preferences respondsToSelector:setLines]) ((void (*)(id, SEL, NSInteger))objc_msgSend)(preferences, setLines, 1);
        ((void (*)(id, SEL, id))objc_msgSend)(menu, setPreferences, preferences);
    }
    button.menu = menu;
    button.showsMenuAsPrimaryAction = YES;
    // Larger text makes iOS draw taller rows, like YouTube's.
    SEL traitOverrides = NSSelectorFromString(@"traitOverrides");
    if ([button respondsToSelector:traitOverrides]) {
        id overrides = ((id (*)(id, SEL))objc_msgSend)(button, traitOverrides);
        SEL setCategory = NSSelectorFromString(@"setPreferredContentSizeCategory:");
        if ([overrides respondsToSelector:setCategory]) {
            ((void (*)(id, SEL, id))objc_msgSend)(overrides, setCategory, UIContentSizeCategoryExtraExtraLarge);
        }
        // The player keeps its controls left-to-right, and the menu would take that from the
        // button: in a right-to-left language it follows the app instead (icons on the right).
        if (UIApplication.sharedApplication.userInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft) {
            SEL setDirection = NSSelectorFromString(@"setLayoutDirection:");
            if ([overrides respondsToSelector:setDirection]) {
                ((void (*)(id, SEL, NSInteger))objc_msgSend)(overrides, setDirection, UITraitEnvironmentLayoutDirectionRightToLeft);
            }
        }
    }
    if (UIApplication.sharedApplication.userInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft) {
        button.semanticContentAttribute = UISemanticContentAttributeForceRightToLeft;
    }
    button.card = sheet;
    button.source = source;
    objc_setAssociatedObject(sheet, YTKACENativeCardAssociation, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [menuHost addSubview:button];
    UIContextMenuInteraction *interaction = button.contextMenuInteraction;
    SEL present = NSSelectorFromString(@"_presentMenuAtLocation:");
    if (interaction == nil || ![interaction respondsToSelector:present]) {
        button.card = nil;
        [button removeFromSuperview];
        return NO;
    }
    YTKACEMenuRowTarget = CGRectGetHeight(rows.firstObject.bounds);
    YTKACEMenuTitleFont = YTKACERowFont(rows.firstObject);
    // iOS keeps more room after the text than YouTube does; widen only if a title would wrap.
    CGFloat longest = 0.0;
    for (UIMenuElement *element in elements) {
        if (element.subtitle.length != 0) continue;
        longest = MAX(longest, ceil([element.title sizeWithAttributes:@{NSFontAttributeName: YTKACEMenuTitleFont ?: [UIFont systemFontOfSize:16.0]}].width));
    }
    CGFloat needed = longest + 98.0;
    // Only a little wider than YouTube's card; longer titles get cut short like YouTube's.
    button.menuWidth = needed > CGRectGetWidth(card) ? MIN(needed, CGRectGetWidth(card) + 24.0) : 0.0;
    // iOS's menu title is the body style; spacing scales with it.
    CGFloat bodySize = [UIFont preferredFontForTextStyle:UIFontTextStyleBody].pointSize;
    YTKACEMenuSpacingScale = YTKACEMenuTitleFont.pointSize > 0.0 && YTKACEMenuTitleFont.pointSize < bodySize
        ? bodySize / YTKACEMenuTitleFont.pointSize : 1.0;
    CGPoint location = CGPointMake(CGRectGetMidX(button.bounds), CGRectGetMidY(button.bounds));
    ((void (*)(id, SEL, CGPoint))objc_msgSend)(interaction, present, location);
    // YouTube's current choice is drawn lighter; light the same row in ours.
    NSString *litTitle = nil;
    for (UIMenuElement *element in elements) {
        if (objc_getAssociatedObject(element, YTKACEActionLitAssociation) != nil) litTitle = element.title;
    }
    if (litTitle.length != 0) {
        for (NSNumber *delay in @[@0.05, @0.2, @0.45]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                UIView *menuView = YTKACEFindViewOfClass(window, @"_UIContextMenuView");
                if (menuView == nil) {
                    for (UIWindow *each in window.windowScene.windows ?: @[]) {
                        menuView = YTKACEFindViewOfClass(each, @"_UIContextMenuView");
                        if (menuView != nil) break;
                    }
                }
                if (menuView == nil) return;
                NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:menuView];
                UILabel *label = nil;
                while (queue.count != 0 && label == nil) {
                    UIView *view = queue.firstObject;
                    [queue removeObjectAtIndex:0];
                    if ([view isKindOfClass:UILabel.class] && [((UILabel *)view).text isEqualToString:litTitle]) label = (UILabel *)view;
                    [queue addObjectsFromArray:view.subviews];
                }
                // The row: the label's nearest ancestor that spans most of the menu's width.
                UIView *cell = label.superview;
                while (cell != nil && cell != menuView && CGRectGetWidth(cell.bounds) < CGRectGetWidth(menuView.bounds) * 0.85) cell = cell.superview;
                if (cell == nil || cell == menuView) return;
                static const void *litKey = &litKey;
                if (objc_getAssociatedObject(cell, litKey) != nil) return;
                UIView *fill = [[UIView alloc] initWithFrame:CGRectInset(cell.bounds, 8.0, 2.0)];
                fill.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
                fill.backgroundColor = [UIColor.labelColor colorWithAlphaComponent:0.12];
                fill.layer.cornerRadius = MIN(16.0, CGRectGetHeight(fill.bounds) * 0.5);
                fill.layer.cornerCurve = kCACornerCurveContinuous;
                fill.userInteractionEnabled = NO;
                [cell insertSubview:fill atIndex:0];
                objc_setAssociatedObject(cell, litKey, fill, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            });
        }
    }
    // iOS ignores a new menu while the last one is still closing. Retry briefly, then
    // show YouTube's card if it's still presented.
    __block NSInteger tries = 0;
    __block void (^verify)(void);
    void (^check)(void) = ^{
        // The check keeps the button (YouTube can throw its source away, and the button with it);
        // letting go of `verify` here frees both once the last check has run.
        void (^again)(void) = verify;
        verify = nil;
        // Only this button's own menu counts: the last one can still be on screen, closing.
        if (button.shown) return;
        UIViewController *card = button.card;
        BOOL cardStillPresented = card.presentingViewController != nil && card.viewIfLoaded.window != nil && !card.isBeingDismissed;
        if (cardStillPresented && button.window != nil && ++tries <= 2) {
            ((void (*)(id, SEL, CGPoint))objc_msgSend)(button.contextMenuInteraction, present, location);
            verify = again;
            again();
            return;
        }
        button.card = nil;
        [button removeFromSuperview];
        if (cardStillPresented) YTKACEShowYouTubeCard(card);
    };
    verify = ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), check);
    };
    verify();
    return YES;
}

// Debug timing: when the last touch lifted, so presents can be timed against it.
static CFTimeInterval YTKACELastTouchUp;
static IMP OriginalSendEvent;
// Debug: what a tap landed on, and what's presented on top right now (a sheet left behind
// would show up here and explain a button that stops responding).
static void YTKACELogTap(UIWindow *window, UITouch *touch) {
    if (!YTKACESheetGlassEnabled()) return;
    UIView *hit = touch.view;
    NSString *identifier = nil;
    for (UIView *view = hit; view != nil && identifier.length == 0; view = view.superview) identifier = view.accessibilityIdentifier;
    NSMutableArray<NSString *> *chain = [NSMutableArray array];
    for (UIViewController *top = window.rootViewController.presentedViewController; top != nil; top = top.presentedViewController) {
        [chain addObject:[NSString stringWithFormat:@"%@%@%@", NSStringFromClass(top.class),
            top.isBeingDismissed ? @"(closing)" : @"", top.view.window == nil ? @"(offscreen)" : @""]];
    }
}

static void YTKACESendEvent(UIWindow *app, SEL selector, UIEvent *event) {
    if (event.type == UIEventTypeTouches) {
        for (UITouch *touch in event.allTouches) {
            if (touch.phase == UITouchPhaseEnded) YTKACELogTap(app, touch);
            if (touch.phase == UITouchPhaseEnded || touch.phase == UITouchPhaseCancelled) YTKACELastTouchUp = CACurrentMediaTime();
        }
    }
    ((void (*)(id, SEL, id))OriginalSendEvent)(app, selector, event);
}

// A popover's frame: iOS's own, or YouTube's GOOPopoverView (black, with the arrow) wrapped
// around the content. Fade every layer between the content and iOS's container.
static void YTKACESetPopoverFrameAlpha(UIViewController *popover, CGFloat alpha) {
    UIView *content = popover.popoverPresentationController.presentedView ?: popover.view;
    for (UIView *view = content; view != nil; view = view.superview) {
        if ([NSStringFromClass(view.class) isEqualToString:@"UITransitionView"] || [view isKindOfClass:UIWindow.class]) break;
        view.alpha = alpha;
    }
    // Newer iOS draws the popover's box and arrow beside its content, not around it: the
    // container holds them all.
    popover.popoverPresentationController.containerView.alpha = alpha;
}

// No menu could stand in for YouTube's hidden card: show the card again, and let it take touches.
static void YTKACEShowYouTubeCard(UIViewController *card) {
    card.view.alpha = 1.0;
    card.view.userInteractionEnabled = YES;
    card.presentationController.containerView.userInteractionEnabled = YES;
    if ([card.presentationController isKindOfClass:UIPopoverPresentationController.class]) YTKACESetPopoverFrameAlpha(card, 1.0);
}

#pragma mark - Our own sheet for YouTube's bottom sheets (iPhone)

// A plain iOS sheet with YouTube's rows rebuilt as native rows, so it moves and stretches like
// any iOS sheet. YouTube's sheet stays up hidden underneath; picking a row presses its row.
@interface YTKACERowSheetController : UIViewController
@property(nonatomic, strong) UIViewController *youtubeSheet;
@property(nonatomic, copy) NSArray<UIAction *> *actions;
@property(nonatomic, copy) NSString *headerTitle;
@property(nonatomic, copy) NSString *headerSubtitle;
@property(nonatomic) BOOL picked;
@property(nonatomic, strong) UIStackView *stack;
@property(nonatomic) CGRect sheetFrameGuess;
@property(nonatomic) BOOL headerLine;
@property(nonatomic) CGFloat fitWidth;
@property(nonatomic) CGFloat headerX;
@property(nonatomic, strong) UIView *pinnedHeader;
@property(nonatomic) BOOL scrolledToTop;
@property(nonatomic) BOOL ownSheet;
@end

@implementation YTKACERowSheetController
- (UIView *)rowForAction:(UIAction *)action index:(NSUInteger)index {
    NSArray<NSString *> *texts = objc_getAssociatedObject(action, YTKACEActionTextsAssociation);
    UIImage *switchImage = objc_getAssociatedObject(action, YTKACEActionSwitchAssociation);
    BOOL trailing = objc_getAssociatedObject(action, YTKACEActionTrailingAssociation) != nil;
    UIImage *trailingImage = objc_getAssociatedObject(action, YTKACEActionTrailingImageAssociation);
    UIButton *row = [UIButton buttonWithType:UIButtonTypeCustom];
    row.tag = (NSInteger)index;
    [row addTarget:self action:@selector(rowTapped:) forControlEvents:UIControlEventTouchUpInside];
    // YouTube's own row height (picker rows are shorter than settings rows).
    NSString *kind = objc_getAssociatedObject(action, YTKACEActionKindAssociation);
    NSString *previousKind = index > 0 ? objc_getAssociatedObject(self.actions[index - 1], YTKACEActionKindAssociation) : nil;
    // Our own sheets (library, player options) have no Cancel row: their last row only
    // differs in kind because the rows above it carry a second line.
    BOOL closer = index > 0 && index == self.actions.count - 1 && [kind isEqualToString:@"GOODialogActionMDCButton"] &&
        ![previousKind isEqualToString:kind] && !self.ownSheet;
    CGFloat height = [objc_getAssociatedObject(action, YTKACEActionHeightAssociation) doubleValue];
    if (height < 30.0) height = 48.0;
    if (closer) height = 48.0;
    CGFloat divider = [objc_getAssociatedObject(action, YTKACEActionDividerAssociation) doubleValue];
    [row.heightAnchor constraintEqualToConstant:height + (closer ? 16.0 : 0.0) + divider].active = YES;
    if (divider > 0.0) {
        // YouTube's group divider: a short gap with a line, inset from both sides.
        UIView *line = [UIView new];
        line.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.15];
        line.translatesAutoresizingMaskIntoConstraints = NO;
        [row addSubview:line];
        [NSLayoutConstraint activateConstraints:@[
            [line.topAnchor constraintEqualToAnchor:row.topAnchor constant:floor((divider - 1.0) / 2.0)],
            [line.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:24.0],
            [line.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-24.0],
            [line.heightAnchor constraintEqualToConstant:1.0],
        ]];
    }
    if (closer) {
        // Cancel sits under a divider, like YouTube's.
        UIView *line = [UIView new];
        line.backgroundColor = UIColor.separatorColor;
        line.translatesAutoresizingMaskIntoConstraints = NO;
        [row addSubview:line];
        [NSLayoutConstraint activateConstraints:@[
            [line.topAnchor constraintEqualToAnchor:row.topAnchor constant:8.0],
            [line.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
            [line.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
            [line.heightAnchor constraintEqualToConstant:1.0 / UIScreen.mainScreen.scale],
        ]];
    }

    UIImageView *icon = [UIImageView new];
    icon.contentMode = UIViewContentModeCenter;
    icon.tintColor = UIColor.labelColor;
    UIImage *image = action.image;
    if (image == nil && action.state == UIMenuElementStateOn) {
        image = [UIImage systemImageNamed:@"checkmark" withConfiguration:
                 [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightSemibold]];
    }
    icon.image = image.renderingMode == UIImageRenderingModeAlwaysOriginal
        ? image : [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    [icon.widthAnchor constraintEqualToConstant:24.0].active = YES;
    [icon.heightAnchor constraintEqualToConstant:24.0].active = YES;

    UILabel *title = [UILabel new];
    title.text = texts.firstObject ?: action.title;
    UIFont *youtubeFont = objc_getAssociatedObject(action, YTKACEActionFontAssociation);
    title.font = youtubeFont ?: [UIFont systemFontOfSize:16.0 weight:trailing ? UIFontWeightMedium : UIFontWeightRegular];
    title.textColor = UIColor.labelColor;
    [title setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIView *titleBlock = title;
    if ((!trailing || trailingImage != nil) && texts.count > 1) {
        // Picker rows (Quality), the current account: a second line under the title.
        UILabel *subtitle = [UILabel new];
        subtitle.text = texts[1];
        subtitle.font = [UIFont systemFontOfSize:13.0];
        subtitle.textColor = UIColor.secondaryLabelColor;
        UIStackView *lines = [[UIStackView alloc] initWithArrangedSubviews:@[title, subtitle]];
        lines.axis = UILayoutConstraintAxisVertical;
        lines.spacing = 2.0;
        titleBlock = lines;
    }
    NSMutableArray<UIView *> *parts = [NSMutableArray arrayWithObjects:icon, titleBlock, [UIView new], nil];
    UIColor *highlight = objc_getAssociatedObject(action, YTKACEActionHighlightAssociation);
    if (highlight != nil) {
        // YouTube's highlight sits inside its own row, a little in from the sheet's edges.
        UIView *fill = [UIView new];
        fill.backgroundColor = highlight;
        fill.userInteractionEnabled = NO;
        fill.translatesAutoresizingMaskIntoConstraints = NO;
        [row insertSubview:fill atIndex:0];
        [NSLayoutConstraint activateConstraints:@[
            [fill.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:8.0],
            [fill.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-8.0],
            [fill.topAnchor constraintEqualToAnchor:row.topAnchor],
            [fill.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
        ]];
    }
    if (switchImage != nil) {
        UIImageView *toggle = [[UIImageView alloc] initWithImage:switchImage];
        // A long title (Portuguese loop row) squeezed the switch to a sliver. Like YouTube's
        // sheet, the switch keeps its size and the title wraps to a second line instead.
        [toggle.widthAnchor constraintEqualToConstant:switchImage.size.width].active = YES;
        [toggle.heightAnchor constraintEqualToConstant:switchImage.size.height].active = YES;
        [toggle setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        title.numberOfLines = 2;
        title.lineBreakMode = NSLineBreakByTruncatingTail;
        [title setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
        [parts addObject:toggle];
    } else if (trailingImage != nil) {
        UIImageView *end = [[UIImageView alloc] initWithImage:[trailingImage imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
        end.tintColor = UIColor.labelColor;
        end.contentMode = UIViewContentModeCenter;
        [end.widthAnchor constraintEqualToConstant:24.0].active = YES;
        [end.heightAnchor constraintEqualToConstant:24.0].active = YES;
        [parts addObject:end];
    } else if (trailing) {
        if (texts.count > 1) {
            UILabel *value = [UILabel new];
            value.text = texts[1];
            value.font = [UIFont systemFontOfSize:title.font.pointSize];
            value.textColor = UIColor.secondaryLabelColor;
            value.lineBreakMode = NSLineBreakByTruncatingTail;
            [value setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
            [parts addObject:value];
        }
        UIImageView *chevron = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.forward" withConfiguration:
            [UIImageSymbolConfiguration configurationWithPointSize:13.0 weight:UIImageSymbolWeightSemibold]]];
        chevron.tintColor = UIColor.secondaryLabelColor;
        [parts addObject:chevron];
    }
    // Put the icon and title where YouTube does (our sheet sits 8pt in from the screen edge).
    CGFloat inset = CGRectGetMinX(self.sheetFrameGuess);
    NSNumber *iconX = objc_getAssociatedObject(action, YTKACEActionIconXAssociation);
    NSNumber *titleX = objc_getAssociatedObject(action, YTKACEActionTitleXAssociation);
    CGFloat leading = 15.0, gap = 14.0;
    // Right-to-left: YouTube's rows don't all report their direction the same way, so their
    // measured spots can't be trusted; use the default spacing.
    if (UIApplication.sharedApplication.userInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft) {
        iconX = nil;
        titleX = nil;
    }
    BOOL noIcon = icon.image == nil && iconX == nil;
    if (noIcon) {
        // No icon column at all (sleep timer): the title starts where YouTube's does.
        [parts removeObject:icon];
        leading = titleX != nil ? MAX(4.0, titleX.doubleValue - inset) : 20.0;
    } else {
        if (iconX != nil) leading = MAX(4.0, iconX.doubleValue - 12.0 - inset);
        if (titleX != nil) gap = MAX(4.0, titleX.doubleValue - inset - leading - 24.0);
    }
    // A spot measured from the wrong edge would push the title out of the row.
    if (leading > 60.0 || gap > 40.0) {
        leading = noIcon ? 20.0 : 15.0;
        gap = 14.0;
    }
    UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:parts];
    content.spacing = 16.0;
    if (!noIcon) [content setCustomSpacing:gap afterView:icon];
    content.alignment = UIStackViewAlignmentCenter;
    content.userInteractionEnabled = NO;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:content];
    // YouTube's right margin, when its row has a right icon to measure.
    NSNumber *gapNumber = objc_getAssociatedObject(action, YTKACEActionTrailingGapAssociation);
    CGFloat trailingGap = gapNumber != nil ? gapNumber.doubleValue : 26.0;
    if (trailingGap > 60.0 || UIApplication.sharedApplication.userInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft) trailingGap = 26.0;
    [NSLayoutConstraint activateConstraints:@[
        [content.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:leading],
        [content.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-trailingGap],
        [content.topAnchor constraintEqualToAnchor:row.topAnchor constant:(closer ? 16.0 : 0.0) + divider],
        [content.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
    ]];
    NSNumber *dim = objc_getAssociatedObject(action, YTKACEActionDimAssociation);
    if (dim != nil) content.alpha = dim.doubleValue;
    return row;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    // In fullscreen YouTube can lay the player out left-to-right in a right-to-left app; the
    // sheet would take that from it, so it follows the app instead.
    NSInteger direction = -1;
    if (UIApplication.sharedApplication.userInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft) {
        direction = UITraitEnvironmentLayoutDirectionRightToLeft;
    }
    SEL traitOverrides = NSSelectorFromString(@"traitOverrides");
    if (direction >= 0 && [self respondsToSelector:traitOverrides]) {
        id overrides = ((id (*)(id, SEL))objc_msgSend)(self, traitOverrides);
        SEL setDirection = NSSelectorFromString(@"setLayoutDirection:");
        if ([overrides respondsToSelector:setDirection]) ((void (*)(id, SEL, NSInteger))objc_msgSend)(overrides, setDirection, direction);
    }
    self.view.backgroundColor = UIColor.clearColor;
    UIScrollView *scroll = [UIScrollView new];
    scroll.alwaysBounceVertical = YES;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];
    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];
    self.stack = stack;
    // The header stays put above the rows (long lists scroll under it, like YouTube's).
    UIStackView *top = [UIStackView new];
    top.axis = UILayoutConstraintAxisVertical;
    top.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:top];
    self.pinnedHeader = top;
    [NSLayoutConstraint activateConstraints:@[
        [top.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:24.0],
        [top.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [top.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:top.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        // Without a header, YouTube's own sheet has 32 above its first row (20 + its 12 grabber strip)
        // and nothing below its last; match it so the rows sit where they do with glass off.
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:self.headerTitle.length != 0 ? 0.0 : 8.0],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:self.headerTitle.length != 0 ? -8.0 : 0.0],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor],
    ]];
    if (self.headerTitle.length != 0) {
        UILabel *title = [UILabel new];
        title.text = self.headerTitle;
        title.font = [UIFont systemFontOfSize:20.0 weight:UIFontWeightBold];
        UILabel *subtitle = [UILabel new];
        subtitle.text = self.headerSubtitle;
        subtitle.font = [UIFont systemFontOfSize:14.0];
        subtitle.textColor = UIColor.secondaryLabelColor;
        subtitle.hidden = self.headerSubtitle.length == 0;
        UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[title, subtitle]];
        header.axis = UILayoutConstraintAxisVertical;
        header.spacing = 2.0;
        header.layoutMarginsRelativeArrangement = YES;
        CGFloat headerInset = self.headerX > 1.0 ? self.headerX - CGRectGetMinX(self.sheetFrameGuess) : 26.0;
        if (headerInset > 60.0 || UIApplication.sharedApplication.userInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft) headerInset = 26.0;
        header.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(4.0, headerInset, 12.0, 20.0);
        [top addArrangedSubview:header];
        if (self.headerLine) {
            UIView *line = [UIView new];
            line.backgroundColor = UIColor.separatorColor;
            [line.heightAnchor constraintEqualToConstant:1.0 / UIScreen.mainScreen.scale].active = YES;
            [top addArrangedSubview:line];
            UIView *gap = [UIView new];
            [gap.heightAnchor constraintEqualToConstant:8.0].active = YES;
            [top addArrangedSubview:gap];
        }
    }
    for (NSUInteger i = 0; i < self.actions.count; i++) [stack addArrangedSubview:[self rowForAction:self.actions[i] index:i]];
    if ([self respondsToSelector:@selector(setContentScrollView:forEdge:)]) {
        [self setContentScrollView:scroll forEdge:NSDirectionalRectEdgeAll];
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // Always open at the first row (iOS can leave the list scrolled while the sheet sizes itself).
    if (!self.scrolledToTop && self.view.window != nil) {
        UIScrollView *scroll = (UIScrollView *)self.stack.superview;
        if ([scroll isKindOfClass:UIScrollView.class]) {
            [scroll setContentOffset:CGPointMake(0.0, -scroll.adjustedContentInset.top) animated:NO];
        }
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    UIScrollView *scroll = (UIScrollView *)self.stack.superview;
    if ([scroll isKindOfClass:UIScrollView.class]) [scroll setContentOffset:CGPointMake(0.0, -scroll.adjustedContentInset.top) animated:NO];
    self.scrolledToTop = YES;
}

- (CGFloat)fittedHeight {
    [self loadViewIfNeeded];
    CGFloat width = self.fitWidth > 1.0 ? self.fitWidth : CGRectGetWidth(UIScreen.mainScreen.bounds);
    CGSize size = [self.stack systemLayoutSizeFittingSize:CGSizeMake(width, UILayoutFittingCompressedSize.height)
                            withHorizontalFittingPriority:UILayoutPriorityRequired
                                  verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    CGFloat header = ((UIStackView *)self.pinnedHeader).arrangedSubviews.count != 0 ?
        [self.pinnedHeader systemLayoutSizeFittingSize:CGSizeMake(width, UILayoutFittingCompressedSize.height)
                         withHorizontalFittingPriority:UILayoutPriorityRequired
                               verticalFittingPriority:UILayoutPriorityFittingSizeLevel].height : 0.0;
    // Above the rows: 24 to the header, then the header, and 8 below the last row; without a
    // header, 24 + 8 above the first row and nothing below (see viewDidLoad).
    return size.height + header + (header > 0.0 ? 24.0 + 8.0 : 24.0 + 8.0);
}

- (void)rowTapped:(UIButton *)sender {
    NSUInteger index = (NSUInteger)sender.tag;
    if (index >= self.actions.count || self.picked) return;
    self.picked = YES;
    void (^handler)(UIAction *) = objc_getAssociatedObject(self.actions[index], YTKACEActionPickAssociation);
    UIAction *action = self.actions[index];
    UIViewController *youtube = self.youtubeSheet;
    if (youtube != nil) objc_setAssociatedObject(youtube, YTKACEPickedSheetAssociation, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self dismissViewControllerAnimated:YES completion:^{
        NSUInteger presentsBefore = YTKACEPresentCount;
        if (handler != nil) handler(action);
        // Whatever the row opens shows up on its own; if YouTube's sheet is still there and
        // opened nothing, it's done.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            // Only if the row opened nothing: closing it then would take the new page down too.
            if (YTKACEPresentCount == presentsBefore && youtube.presentingViewController != nil &&
                youtube.presentedViewController == nil && !youtube.isBeingDismissed) {
                [youtube dismissViewControllerAnimated:NO completion:nil];
            }
        });
    }];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    // Closed without a pick (dragged down, tapped outside): YouTube's hidden sheet goes too.
    if (!self.picked && self.isBeingDismissed) {
        UIViewController *youtube = self.youtubeSheet;
        if (youtube.presentingViewController != nil && !youtube.isBeingDismissed) {
            [youtube dismissViewControllerAnimated:NO completion:nil];
        }
    }
}
@end

static NSArray<UIButton *> *YTKACESortedRows(UIView *root, BOOL cells) {
    NSMutableArray<UIButton *> *rows = [NSMutableArray array];
    YTKACEAllowCellRows = cells;
    YTKACECollectMenuRows(root, rows);
    YTKACEAllowCellRows = NO;
    YTKACESortMenuRows(rows);
    return rows;
}

// Present YouTube's bottom sheet hidden, then our own sheet on top built from its rows.
// Returns NO (nothing presented) when the sheet has no rows to rebuild.
static BOOL YTKACEPresentRowSheet(UIViewController *receiver, SEL selector, UIViewController *controller, id completion) {
    if (@available(iOS 16.0, *)) {} else return NO;
    [controller loadViewIfNeeded];
    [controller.view setNeedsLayout];
    [controller.view layoutIfNeeded];
    if (YTKACESortedRows(controller.view, NO).count == 0) return NO;
    const BOOL ownSheet = YTKACEOwnSheetPresenting();
    controller.view.alpha = 0.0;
    __weak UIViewController *weakSheet = controller;
    void (^done)(void) = completion;
    void (^shown)(void) = ^{
        UIViewController *sheet = weakSheet;
        if (sheet == nil) return;
        UIView *container = sheet.presentationController.containerView;
        container.alpha = 0.0;
        container.userInteractionEnabled = NO;
        sheet.view.userInteractionEnabled = NO;
        // Same rows a pick looks up later (YouTube's wrapped rows too, like Report on the fullscreen ⋯),
        // so a row's index points at the same row when it's pressed.
        NSArray<UIButton *> *rows = YTKACESortedRows(sheet.view, YES);
        NSArray<UIAction *> *actions = YTKACEMenuActionsForRows(sheet, rows, CGRectGetWidth(UIScreen.mainScreen.bounds) - 98.0, nil);
        if (actions.count == 0) {
            sheet.view.alpha = 1.0;
            container.alpha = 1.0;
            container.userInteractionEnabled = YES;
            sheet.view.userInteractionEnabled = YES;
            if (done != nil) done();
            return;
        }
        YTKACERowSheetController *ours = [YTKACERowSheetController new];
        ours.youtubeSheet = sheet;
        ours.ownSheet = ownSheet;
        // Rows were measured from YouTube's sheet edge; iPad sets its own offset below.
        UIView *youtubeContainer = YTKACEFindViewOfClass(sheet.view, @"YTSheetContainerView");
        CGFloat containerX = youtubeContainer != nil ? CGRectGetMinX([youtubeContainer convertRect:youtubeContainer.bounds toView:nil]) : 0.0;
        // YTKACE's own sheets (they have a header) keep their inset with glass off too, so place their rows
        // where they really are; YouTube's sit flush when shown, so use their sheet-relative spots.
        BOOL ownSheet = YTKACEFindViewOfClass(sheet.view, @"YTActionSheetHeaderView") != nil;
        ours.sheetFrameGuess = ownSheet ? CGRectMake(-containerX, 0.0, 0.0, 0.0) : CGRectZero;
        ours.actions = actions;
        UIView *header = YTKACEFindViewOfClass(sheet.view, @"YTActionSheetHeaderView");
        NSMutableArray<NSString *> *headerTexts = [NSMutableArray array];
        NSMutableArray<UIView *> *queue = header != nil ? [NSMutableArray arrayWithObject:header] : [NSMutableArray array];
        while (queue.count != 0) {
            UIView *view = queue.firstObject;
            [queue removeObjectAtIndex:0];
            if ([view isKindOfClass:UILabel.class] && !view.hidden) {
                UILabel *label = (UILabel *)view;
                NSString *text = label.text.length != 0 ? label.text : label.attributedText.string;
                if (text.length != 0) {
                    if (headerTexts.count == 0) {
                        CGRect labelFrame = [label convertRect:label.bounds toView:nil];
                        ours.headerX = label.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft ?
                            CGRectGetWidth(UIScreen.mainScreen.bounds) - CGRectGetMaxX(labelFrame) - containerX :
                            CGRectGetMinX(labelFrame) - containerX;
                    }
                    [headerTexts addObject:text];
                }
            }
            [queue addObjectsFromArray:view.subviews];
        }
        // YouTube draws a line under some headers (download sheet) but not others (SponsorBlock).
        BOOL headerLine = NO;
        for (UIView *subview in header.subviews) {
            CGFloat alpha = 0.0;
            [subview.backgroundColor getWhite:NULL alpha:&alpha];
            if (!subview.hidden && subview.alpha > 0.01 && alpha > 0.01 && CGRectGetHeight(subview.bounds) <= 1.5 &&
                CGRectGetWidth(subview.bounds) > CGRectGetWidth(header.bounds) * 0.5) headerLine = YES;
        }
        ours.headerLine = headerLine;
        ours.headerTitle = headerTexts.firstObject;
        ours.headerSubtitle = headerTexts.count > 1 ? headerTexts[1] : nil;
        ours.modalPresentationStyle = UIModalPresentationPageSheet;
        UISheetPresentationController *native = ours.sheetPresentationController;
        __weak YTKACERowSheetController *weakOurs = ours;
        if (@available(iOS 16.0, *)) {
            native.detents = @[[UISheetPresentationControllerDetent customDetentWithIdentifier:@"ytkace.rows"
                resolver:^CGFloat(id<UISheetPresentationControllerDetentResolutionContext> context) {
                    // Long lists stop short of full height: a full-height sheet loses its glass.
                    CGFloat fitted = [weakOurs fittedHeight];
                    CGFloat cap = context.maximumDetentValue * 0.82;
                    return fitted > cap ? cap : fitted;
                }]];
        }
        native.prefersGrabberVisible = YES;
        // Full size, not iOS 26's slightly shrunk small sheet, so rows match YouTube's.
        SEL noShrink = NSSelectorFromString(@"_setDisableSolariumInsets:");
        if ([native respondsToSelector:noShrink]) ((void (*)(id, SEL, BOOL))objc_msgSend)(native, noShrink, YES);
        CGFloat youtubeWidth = CGRectGetWidth(YTKACEFindViewOfClass(sheet.view, @"YTSheetContainerView").bounds);
        BOOL pad = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
        if (pad) {
            // Compact width makes the iPad sheet sit on the bottom edge like YouTube's, not float in the middle.
            native.overrideTraitCollection = [UITraitCollection traitCollectionWithHorizontalSizeClass:UIUserInterfaceSizeClassCompact];
            if (youtubeWidth > 1.0) {
                // Same width as YouTube's sheet (full in portrait, a centered column in landscape).
                CGFloat screenWidth = CGRectGetWidth(sheet.view.window.bounds);
                ours.sheetFrameGuess = CGRectMake((screenWidth - youtubeWidth) / 2.0 - containerX, 0.0, 0.0, 0.0);
                ours.fitWidth = youtubeWidth;
                objc_setAssociatedObject(ours, YTKACESheetWidthAssociation, @(youtubeWidth), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
        BOOL phoneLandscape = !pad && CGRectGetWidth(UIScreen.mainScreen.bounds) > CGRectGetHeight(UIScreen.mainScreen.bounds);
        if (phoneLandscape) {
            // iPhone landscape: pin the sheet to the bottom edge at YouTube's width instead of going
            // full screen, so it stays short, swipes away and stretches like a normal sheet.
            CGFloat screenWidth = CGRectGetWidth(UIScreen.mainScreen.bounds);
            UIEdgeInsets safe = sheet.view.window.safeAreaInsets;
            // Full-width YouTube sheets (the classic quality list) would run under the notch: use a
            // column the width of YouTube's other landscape sheets (the gear menu).
            CGFloat width = youtubeWidth > 1.0 && youtubeWidth < screenWidth * 0.9 ? youtubeWidth : 400.0;
            width = MIN(width, screenWidth - 2.0 * MAX(safe.left, safe.right));
            if (@available(iOS 16.0, *)) {
                native.prefersEdgeAttachedInCompactHeight = YES;
                native.widthFollowsPreferredContentSizeWhenEdgeAttached = YES;
            }
            ours.fitWidth = width;
            ours.sheetFrameGuess = CGRectZero;
            ours.preferredContentSize = CGSizeMake(width, [ours fittedHeight]);
            objc_setAssociatedObject(ours, YTKACESheetWidthAssociation, @(width), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        [sheet presentViewController:ours animated:YES completion:nil];
        if ((pad && youtubeWidth > 1.0) || phoneLandscape) {
            // The sheet's view only exists once the presentation has started.
            // It can still be missing on the next pass (a busy first open), so retry a few times.
            __weak YTKACERowSheetController *weakOurs = ours;
            __block void (^narrow)(NSInteger) = nil;
            void (^attempt)(NSInteger) = ^(NSInteger tries) {
                YTKACERowSheetController *strong = weakOurs;
                if (strong == nil) return;
                if (strong.presentationController.presentedView == nil && tries > 0) {
                    void (^again)(NSInteger) = narrow;
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.03 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ again(tries - 1); });
                    return;
                }
                YTKACENarrowNativeSheet(strong);
            };
            narrow = attempt;
            dispatch_async(dispatch_get_main_queue(), ^{ attempt(10); });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ narrow = nil; });
        }
        if (done != nil) done();
    };
    ((void (*)(id, SEL, id, BOOL, id))OriginalPresentController)(receiver, selector, controller, NO, shown);
    return YES;
}

static void YTKACEPresentController(UIViewController *receiver, SEL selector, UIViewController *controller,
                                    BOOL animated, id completion) {
    if (![NSStringFromClass(controller.class) hasPrefix:@"_UI"]) YTKACEPresentCount++;

    static Class contextual, bottomSheet, popover;
    if (contextual == Nil) contextual = NSClassFromString(@"YTContextualSheetViewController");
    if (popover == Nil) popover = NSClassFromString(@"YTPopoverViewController");
    if (bottomSheet == Nil) bottomSheet = NSClassFromString(@"YTBottomSheetController");
    // iPhone (portrait): our own native sheet with YouTube's rows, so it moves and stretches like iOS's.
    if (bottomSheet != Nil && [controller isKindOfClass:bottomSheet] && YTKACESheetGlassEnabled() &&
        YTKACEPresentRowSheet(receiver, selector, controller, completion)) {
        return;
    }
    if (bottomSheet != Nil && [controller isKindOfClass:bottomSheet] && YTKACESheetGlassEnabled() &&
        YTKACEMakeNativeSheet(controller)) {
        ((void (*)(id, SEL, id, BOOL, id))OriginalPresentController)(receiver, selector, controller, animated, completion);
        // Narrow it now so the sheet rises at its final width instead of shrinking mid-way.
        YTKACENarrowNativeSheet(controller);
        return;
    }
    BOOL isPopover = popover != Nil && [controller isKindOfClass:popover];
    if (((contextual != Nil && [controller isKindOfClass:contextual]) || isPopover) && YTKACESheetGlassEnabled()) {
        // YouTube's card goes up hidden so it places itself (its spot depends on the screen,
        // the ⋯ and the tab bar) and stays alive under the menu; picking a row presses it.
        SEL sourceGetter = NSSelectorFromString(@"sourceView");
        UIView *source = YTKACENativeMenuPending() ? YTKACENativeMenuSource : nil;
        if (source == nil && [controller respondsToSelector:sourceGetter]) {
            source = ((id (*)(id, SEL))objc_msgSend)(controller, sourceGetter);
        }
        if (source == nil && isPopover) source = controller.popoverPresentationController.sourceView;
        if (source == nil && isPopover) source = YTKACELastMenuSource;
        if ([source isKindOfClass:UIView.class]) YTKACELastMenuSource = source;
        YTKACENativeMenuRequested = 0.0;
        if ([source isKindOfClass:UIView.class]) {
            [controller loadViewIfNeeded];
            [controller.view layoutIfNeeded];
            NSMutableArray<UIButton *> *earlyRows = [NSMutableArray array];
            YTKACECollectMenuRows(controller.view, earlyRows);
            // A list whose cells aren't built yet (Audio Track) has 2+ sheet actions; the speed
            // slider has one. Lists wait for their cells; everything else shows right away.
            NSUInteger sheetActions = 0;
            @try {
                id sheetController = [controller valueForKey:@"delegate"];
                id actions = [sheetController valueForKey:@"actions"];
                if ([actions isKindOfClass:NSArray.class]) sheetActions = [(NSArray *)actions count];
            } @catch (__unused NSException *exception) {}
            BOOL cellList = earlyRows.count == 0 && sheetActions >= 2;
            if (earlyRows.count == 0 && !isPopover && !cellList) {
                // Not a list (e.g. the speed slider): YouTube's own card, with its own animation.
                ((void (*)(id, SEL, id, BOOL, id))OriginalPresentController)(receiver, selector, controller, animated, completion);
                return;
            }
            SEL overlay = NSSelectorFromString(@"setUsesOverlayBackground:");
            if ([controller respondsToSelector:overlay]) ((void (*)(id, SEL, BOOL))objc_msgSend)(controller, overlay, NO);
            controller.view.alpha = 0.0;
            __weak UIViewController *weakSheet = controller;
            void (^done)(void) = completion;
            if (isPopover) controller.popoverPresentationController.backgroundColor = UIColor.clearColor;
            void (^build)(void) = ^{
                UIViewController *sheet = weakSheet;
                // A popover's own frame (background, arrow) shows even with its content hidden.
                UIView *frame = isPopover ? sheet.popoverPresentationController.presentedView : nil;
                frame.alpha = 0.0;
                YTKACEAllowCellRows = YES;
                BOOL built = sheet != nil && YTKACEPresentNativeMenuForSheet(sheet, source);
                YTKACEAllowCellRows = NO;
                if (sheet != nil && !built) {
                    sheet.view.alpha = 1.0;
                    frame.alpha = 1.0;
                    if (isPopover) YTKACESetPopoverFrameAlpha(sheet, 1.0);
                } else if (built) {
                    // The hidden card stays up under our menu only so its rows can be pressed;
                    // it must never catch touches, or the app feels frozen right after the menu closes.
                    sheet.presentationController.containerView.userInteractionEnabled = NO;
                    sheet.view.userInteractionEnabled = NO;
                }
                if (built && isPopover) {
                    // Keep the popover's frame (YouTube's black box and arrow) out of sight while
                    // our menu stands in for it.
                    YTKACESetPopoverFrameAlpha(sheet, 0.0);
                }
                if (done != nil) done();
            };
            // Some cards fill in their rows a moment after they appear (Accounts: the account
            // rows, Add a kid account, Incognito). Build the menu once the rows stop changing.
            __block NSString *lastRows = nil;
            __block NSUInteger checks = 0;
            __block NSUInteger photoChecks = 0;
            // The loop holds itself through `settle` and lets go (settle = nil) once it builds; each
            // call runs on a strong local copy, so the block stays alive while it runs.
            __block void (^settle)(void) = nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-retain-cycles"
            settle = ^{
                UIViewController *sheet = weakSheet;
                NSMutableArray<UIButton *> *rows = [NSMutableArray array];
                if (sheet != nil) {
                    YTKACEAllowCellRows = YES;
                    YTKACECollectMenuRows(sheet.view, rows);
                    YTKACEAllowCellRows = NO;
                }
                NSMutableString *shape = [NSMutableString string];
                // A short row after the first (the header) is a row still loading: Accounts shows
                // blank 36pt rows for a moment before the accounts fill in.
                BOOL loading = NO;
                // A list of bare cells (Audio Track) can end in a 34pt row, and it isn't loading.
                const BOOL cellRun = rows.count != 0 && ![rows.firstObject isKindOfClass:UIButton.class];
                for (UIButton *row in rows) {
                    CGFloat height = CGRectGetHeight(row.bounds);
                    [shape appendFormat:@"%.0f,", height];
                    // Not loading: a row YouTube keeps hidden (Audio Track with one track, no height) or
                    // the short gap between groups (More's 9pt divider). Quality's rows are 42pt;
                    // Accounts' blank placeholders are 36pt.
                    if (!cellRun && row != rows.firstObject && height >= 20.0 && height < 40.0) loading = YES;
                }
                // Accounts' photos load after their rows are laid out: give them a moment (0.25s) more.
                if (!loading && photoChecks < 6) {
                    for (UIButton *row in rows) {
                        if (!YTKACERowPhotoLoading(row)) continue;
                        photoChecks++;
                        loading = YES;
                        break;
                    }
                }
                checks++;
                // The system fades a popover's box in as it appears, undoing the hide; keep it hidden.
                if (isPopover && sheet != nil) YTKACESetPopoverFrameAlpha(sheet, 0.0);
                BOOL steady = lastRows != nil && [shape isEqualToString:lastRows] && !loading;
                if (sheet == nil || steady || checks >= 18) {
                    settle = nil;
                    build();
                    return;
                }
                lastRows = shape;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.04 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    void (^again)(void) = settle;
                    if (again != nil) again();
                });
            };
#pragma clang diagnostic pop
            void (^shown)(void) = ^{
                void (^first)(void) = settle;
                if (first != nil) first();
            };
            ((void (*)(id, SEL, id, BOOL, id))OriginalPresentController)(receiver, selector, controller, NO, shown);
            if (isPopover) {
                // Hide the whole popover (its black frame and arrow included) from the start;
                // it's only shown again if it can't be turned into a menu.
                UIPopoverPresentationController *popoverController = controller.popoverPresentationController;
                popoverController.presentedView.alpha = 0.0;
                YTKACESetPopoverFrameAlpha(controller, 0.0);
                dispatch_async(dispatch_get_main_queue(), ^{
                    UIViewController *sheet = weakSheet;
                    if (sheet.view.alpha < 0.01) YTKACESetPopoverFrameAlpha(sheet, 0.0);
                });
            }
            return;
        }
    }
    ((void (*)(id, SEL, id, BOOL, id))OriginalPresentController)(receiver, selector, controller, animated, completion);
}

// Debug: every sheet/menu close, so a sheet that never closes can be spotted.
static IMP OriginalDismissController;
static void YTKACEDismissController(UIViewController *receiver, SEL selector, BOOL animated, id completion) {
    UIViewController *closing = receiver.presentedViewController ?: receiver;
    NSString *name = NSStringFromClass(closing.class);
    // A picked row presses YouTube's row on its hidden sheet, and YouTube then closes that sheet
    // animated before opening what the row leads to (Quality, Speed...). Nobody sees it, so skip
    // the half-second animation; everything else closes as before.
    if (animated && objc_getAssociatedObject(closing, YTKACEPickedSheetAssociation) != nil &&
        closing.presentedViewController == nil && closing.view.alpha < 0.01) {
        animated = NO;
    }
    if ([name hasPrefix:@"YT"] || [name hasPrefix:@"_UIContextMenu"]) {
    }
    ((void (*)(id, SEL, BOOL, id))OriginalDismissController)(receiver, selector, animated, completion);
}

__attribute__((constructor)) static void YTKACEInstallNativeMenus(void) {
    if (!YTKACELiquidGlassAvailable()) return;
    // YouTube can make every view left-to-right by default (Hebrew on some accounts). iOS's menus
    // and our sheets then lay out left-to-right too, with the icons on the wrong side: inside them,
    // views go back to following the language.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (UIApplication.sharedApplication.userInterfaceLayoutDirection != UIUserInterfaceLayoutDirectionRightToLeft) return;
        NSMutableArray<Class> *containers = [NSMutableArray arrayWithObject:YTKACERowSheetController.class];
        Class menu = NSClassFromString(@"_UIContextMenuContainerView");
        if (menu != Nil && [menu conformsToProtocol:@protocol(UIAppearanceContainer)]) [containers addObject:menu];
        for (Class container in containers) {
            [[UIView appearanceWhenContainedInInstancesOfClasses:@[container]]
                setSemanticContentAttribute:UISemanticContentAttributeUnspecified];
        }
    });
    YTKACEInstallInstanceHook(@"UIViewController", @"presentViewController:animated:completion:",
                              (IMP)YTKACEPresentController, &OriginalPresentController);
    YTKACEInstallInstanceHook(@"YTSheetContainerView", @"viewPortBottomOffset",
                              (IMP)YTKACEViewPortBottomOffset, &OriginalViewPortBottomOffset);
    YTKACEInstallInstanceHook(@"YTSheetContainerView", @"sheetBottomOffset",
                              (IMP)YTKACESheetBottomOffset, &OriginalSheetBottomOffset);
    YTKACEInstallInstanceHook(@"YTSheetContainerView", @"canExtendSheet",
                              (IMP)YTKACECanExtendSheet, &OriginalCanExtendSheet);
    YTKACEInstallInstanceHook(@"UIWindow", @"sendEvent:", (IMP)YTKACESendEvent, &OriginalSendEvent);
    YTKACEInstallInstanceHook(@"UIViewController", @"dismissViewControllerAnimated:completion:",
                              (IMP)YTKACEDismissController, &OriginalDismissController);
    YTKACEInstallInstanceHook(@"_UIContextMenuPlatformMetrics", @"menuMaximumHeight",
                              (IMP)YTKACEMenuMaxHeight, &OriginalMenuMaxHeight);
    YTKACEInstallInstanceHook(@"_UIContextMenuPlatformMetrics", @"titleFont",
                              (IMP)YTKACEMenuTitleFontGetter, &OriginalMenuTitleFont);
    YTKACEInstallInstanceHook(@"_UIContextMenuPlatformMetrics", @"itemTopToFirstBaseline",
                              (IMP)YTKACETopToBaseline, &OriginalTopToBaseline);
    YTKACEInstallInstanceHook(@"_UIContextMenuPlatformMetrics", @"itemLastBaselineToBottom",
                              (IMP)YTKACEBaselineToBottom, &OriginalBaselineToBottom);
    YTKACEInstallInstanceHook(@"_UIContextMenuPlatformMetrics", @"itemTopToFirstBaselineWithSubtitle",
                              (IMP)YTKACETopToBaselineSub, &OriginalTopToBaselineSub);
    YTKACEInstallInstanceHook(@"_UIContextMenuPlatformMetrics", @"itemLastBaselineToBottomWithSubtitle",
                              (IMP)YTKACEBaselineToBottomSub, &OriginalBaselineToBottomSub);
    YTKACEInstallInstanceHook(@"UIDropShadowView", @"setFrame:", (IMP)YTKACEShadowSetFrame, &OriginalShadowSetFrame);
    YTKACEInstallInstanceHook(@"UIDropShadowView", @"setBounds:", (IMP)YTKACEShadowSetBounds, &OriginalShadowSetBounds);
}
