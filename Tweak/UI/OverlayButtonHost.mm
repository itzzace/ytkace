#import "OverlayButtonHost.h"
#import "OverlayButtonLayout.h"
#import "../Features/Downloads/DownloadLog.h"
#import "../YTKACE.h"
#import "../Runtime/Hooking.h"
#import "../Runtime/Preferences.h"

#import <math.h>
#import <objc/runtime.h>
#import <objc/message.h>

static IMP OriginalControlsOverlayLayout;
static IMP OriginalControlsSetOverlayVisible;
static IMP OriginalControlsSetControlsVisible;
static IMP OriginalVideoSetOverlayVisible;
static IMP OriginalVideoSetControlsVisible;
static IMP OriginalControlsSetHidden;
static IMP OriginalPlayerBarHitTest;
static NSHashTable<UIStackView *> *YTKACEBottomStacks;
static NSHashTable<UIStackView *> *YTKACEFullscreenStacks;
static IMP OriginalFullscreenActionsHitTest;
static const void *YTKACEOverlayStackAssociation = &YTKACEOverlayStackAssociation;
static const void *YTKACEOverlayTrailingAssociation = &YTKACEOverlayTrailingAssociation;
static const void *YTKACEOverlayLeadingAssociation = &YTKACEOverlayLeadingAssociation;
static const void *YTKACEOverlayLeftSideAssociation = &YTKACEOverlayLeftSideAssociation;
static const void *YTKACEOverlayAlignmentAssociation = &YTKACEOverlayAlignmentAssociation;
static const void *YTKACEOverlayZoneStacksAssociation = &YTKACEOverlayZoneStacksAssociation;
static const void *YTKACEOverlayGroupAssociation = &YTKACEOverlayGroupAssociation;
static const void *YTKACEOverlayPlacedAssociation = &YTKACEOverlayPlacedAssociation;
static const void *YTKACETopSlotsAssociation = &YTKACETopSlotsAssociation;
static const void *YTKACEOverlayMadeAssociation = &YTKACEOverlayMadeAssociation;
static const void *YTKACEOverlayAnchorAssociation = &YTKACEOverlayAnchorAssociation;
static const void *YTKACEOverlayOwnerAssociation = &YTKACEOverlayOwnerAssociation;
static const void *YTKACEOverlayRetryAssociation = &YTKACEOverlayRetryAssociation;
static NSString *YTKACECurrentOverlayGroup;
static NSMutableArray<NSDictionary *> *YTKACEOverlayConfigurators;
static BOOL YTKACENativeControlsVisible = YES;

static void YTKACEFindSettingsControlInView(UIView *view,
                                            UIView *excluded,
                                            UIView *coordinateView,
                                            UIView **best,
                                            CGFloat *bestScore) {
    if (view == excluded || [view isDescendantOfView:excluded] ||
        view.hidden || view.alpha < 0.05) {
        return;
    }
    NSString *hint = [[NSString stringWithFormat:@"%@ %@ %@",
        view.accessibilityIdentifier ?: @"", view.accessibilityLabel ?: @"",
        NSStringFromClass(view.class)] lowercaseString];
    if (([view isKindOfClass:UIControl.class] ||
         [view isKindOfClass:UIImageView.class]) &&
        ([hint containsString:@"settings"] || [hint containsString:@"gear"]) &&
        !CGRectIsEmpty(view.bounds)) {
        CGRect frame = [view convertRect:view.bounds toView:coordinateView];
        CGFloat width = CGRectGetWidth(coordinateView.bounds);
        CGFloat height = CGRectGetHeight(coordinateView.bounds);
        CGFloat centerX = CGRectGetMidX(frame);
        CGFloat centerY = CGRectGetMidY(frame);
        if (isfinite(centerX) && isfinite(centerY) &&
            centerX > width * 0.55 && centerY < height * 0.35 &&
            CGRectIntersectsRect(frame, coordinateView.bounds)) {
            CGFloat score = centerX - centerY * 0.2;
            if (*best == nil || score > *bestScore) {
                *best = view;
                *bestScore = score;
            }
        }
    }
    for (UIView *subview in view.subviews) {
        YTKACEFindSettingsControlInView(subview, excluded, coordinateView,
                                        best, bestScore);
    }
}

static BOOL YTKACEIsTopTrailingControl(UIView *view, UIView *overlay) {
    CGRect frame = [view convertRect:view.bounds toView:overlay];
    CGFloat width = CGRectGetWidth(overlay.bounds);
    CGFloat height = CGRectGetHeight(overlay.bounds);
    CGFloat centerX = CGRectGetMidX(frame);
    CGFloat centerY = CGRectGetMidY(frame);
    return isfinite(centerX) && isfinite(centerY) &&
        centerX > width * 0.55 && centerY < height * 0.35 &&
        CGRectIntersectsRect(frame, overlay.bounds);
}

static UIView *YTKACEOverflowControl(UIView *overlay) {
    SEL selector = NSSelectorFromString(@"overflowButton");
    if (![overlay respondsToSelector:selector]) return nil;
    UIView *button = ((id (*)(id, SEL))objc_msgSend)(overlay, selector);
    if (![button isKindOfClass:UIView.class] || button.hidden ||
        button.alpha < 0.05 || CGRectIsEmpty(button.bounds)) {
        return nil;
    }
    return YTKACEIsTopTrailingControl(button, overlay) ? button : nil;
}

static UIView *YTKACEFindSettingsControl(UIView *overlay, UIView *excluded) {
    UIView *best = nil;
    CGFloat bestScore = -CGFLOAT_MAX;
    YTKACEFindSettingsControlInView(overlay, excluded, overlay,
                                    &best, &bestScore);
    if (best == nil && overlay.window != nil) {
        YTKACEFindSettingsControlInView(overlay.window, excluded, overlay,
                                        &best, &bestScore);
    }
    return best;
}

static NSMutableDictionary *YTKACEAlignmentState(UIView *overlay) {
    NSMutableDictionary *state = objc_getAssociatedObject(
        overlay, YTKACEOverlayAlignmentAssociation);
    if (state == nil) {
        state = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(overlay, YTKACEOverlayAlignmentAssociation,
                                 state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return state;
}

static UIView *YTKACEFindIdentified(UIView *view, NSString *identifier, NSArray<UIView *> *skip, int depth);
static BOOL YTKACEViewShown(UIView *view);

// Rightmost of YouTube's top buttons, only when they are reordered.
static UIView *YTKACERightmostNativeTop(UIView *overlay, UIView *skip) {
    if ([YTKACENativeTopOrder() isEqualToArray:YTKACENativeTopDefaultOrder()]) return nil;
    UIView *best = nil;
    CGFloat bestX = -CGFLOAT_MAX;
    NSArray *skipped = skip != nil ? @[skip] : @[];
    for (NSString *identifier in YTKACENativeTopIdentifiers().allValues) {
        UIView *view = YTKACEFindIdentified(overlay, identifier, skipped, 0);
        if (view == nil || !YTKACEViewShown(view)) continue;
        const CGFloat maxX = CGRectGetMaxX([view convertRect:view.bounds toView:overlay]);
        if (maxX > bestX) {
            bestX = maxX;
            best = view;
        }
    }
    return best;
}

// The outermost of YouTube's top buttons when the row sits on the left (right-to-left languages
// mirror it): whatever the saved order puts at the edge.
static UIView *YTKACELeftmostNativeTop(UIView *overlay, UIView *skip) {
    UIView *best = nil;
    CGFloat bestX = CGFLOAT_MAX;
    NSArray *skipped = skip != nil ? @[skip] : @[];
    for (NSString *identifier in YTKACENativeTopIdentifiers().allValues) {
        UIView *view = YTKACEFindIdentified(overlay, identifier, skipped, 0);
        if (view == nil || !YTKACEViewShown(view)) continue;
        const CGFloat minX = CGRectGetMinX([view convertRect:view.bounds toView:overlay]);
        if (minX < bestX) {
            bestX = minX;
            best = view;
        }
    }
    return best;
}

static BOOL YTKACEAlignOverlayStack(UIView *overlay, UIStackView *stack) {
    NSLayoutConstraint *trailing = objc_getAssociatedObject(
        overlay, YTKACEOverlayTrailingAssociation);
    if (trailing == nil) return NO;

    NSMutableDictionary *state = YTKACEAlignmentState(overlay);
    CGSize size = overlay.bounds.size;
    CGSize oldSize = [state[@"size"] CGSizeValue];
    if (fabs(size.width - oldSize.width) > 1.0 ||
        fabs(size.height - oldSize.height) > 1.0) {
        [state removeAllObjects];
        state[@"size"] = [NSValue valueWithCGSize:size];
    }
    UIWindow *window = overlay.window;
    CGSize windowSize = window != nil ? window.bounds.size : CGSizeZero;
    BOOL fillsLandscapeWindow = windowSize.width > windowSize.height &&
        CGRectGetWidth(overlay.bounds) >= windowSize.width * 0.94;
    CGFloat constant = fillsLandscapeWindow ? -20.0 : -8.0;
    NSNumber *previous = state[@"constant"];
    BOOL hasGearAlignment = [state[@"hasGearAlignment"] boolValue];
    UIView *gear = YTKACEOverflowControl(overlay) ?:
        YTKACEFindSettingsControl(overlay, stack);
    // With YouTube's top buttons reordered the gear may not be last; line up
    // under whichever is rightmost.
    UIView *rightmost = YTKACERightmostNativeTop(overlay, stack);
    if (rightmost != nil) gear = rightmost;
    // Our own buttons can be last in the top row too.
    NSDictionary *zoneStacks = objc_getAssociatedObject(overlay, YTKACEOverlayZoneStacksAssociation);
    NSArray *spread = objc_getAssociatedObject(zoneStacks[YTKACEOverlayZoneTop], YTKACETopSlotsAssociation);
    NSValue *lastSlot = [spread.firstObject lastObject];
    NSLayoutConstraint *leading = objc_getAssociatedObject(overlay, YTKACEOverlayLeadingAssociation);
    // Which side YouTube's top row is on. While its buttons can't be found (fading, not laid out
    // yet) the side found last stays, so our row doesn't start on the wrong side and jump; before
    // that, the app's language decides.
    NSNumber *knownSide = objc_getAssociatedObject(overlay, YTKACEOverlayLeftSideAssociation);
    BOOL leftSide = knownSide != nil ? knownSide.boolValue :
        UIApplication.sharedApplication.userInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    if (gear != nil) {
        CGRect gearFrame = [gear.superview convertRect:gear.frame toView:overlay];
        leftSide = CGRectGetMidX(gearFrame) < CGRectGetMidX(overlay.bounds);
        objc_setAssociatedObject(overlay, YTKACEOverlayLeftSideAssociation, @(leftSide), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (leading == nil) leftSide = NO;
    if (leftSide) {
        UIView *edge = gear != nil ? (YTKACELeftmostNativeTop(overlay, stack) ?: gear) : nil;
        CGFloat leftConstant = leading.active ? leading.constant : 10.0;
        if (edge != nil) {
            CGRect frame = [edge.superview convertRect:edge.frame toView:overlay];
            CGFloat safeLeading = CGRectGetMinX(overlay.safeAreaLayoutGuide.layoutFrame);
            CGFloat center = CGRectGetMidX(frame);
            if (isfinite(center)) leftConstant = MAX(-20.0, MIN(160.0, center - 20.0 - safeLeading));
        }
        [UIView performWithoutAnimation:^{
            trailing.active = NO;
            leading.constant = leftConstant;
            leading.active = YES;
        }];
        state[@"hasGearAlignment"] = @YES;
        state[@"ready"] = @YES;
        return YES;
    }
    if (leading.active) {
        [UIView performWithoutAnimation:^{
            leading.active = NO;
            trailing.active = YES;
        }];
    }
    if (gear != nil) {
        CGRect frame = [gear.superview convertRect:gear.frame toView:overlay];
        if (lastSlot != nil && CGRectGetMidX(lastSlot.CGRectValue) > CGRectGetMidX(frame)) frame = lastSlot.CGRectValue;
        CGFloat safeTrailing = CGRectGetMaxX(overlay.safeAreaLayoutGuide.layoutFrame);
        CGFloat center = CGRectGetMidX(frame);
        if (isfinite(center) && center > 0.0 && safeTrailing > 0.0) {
            constant = MIN(20.0, MAX(-160.0,
                center + 20.0 - safeTrailing));
            hasGearAlignment = YES;
            state[@"hasGearAlignment"] = @YES;
        }
    } else if (hasGearAlignment && previous != nil) {
        constant = previous.doubleValue;
    }

    NSUInteger stable = [state[@"stable"] unsignedIntegerValue];
    if (previous != nil && fabs(previous.doubleValue - constant) < 0.5) {
        stable += 1;
    } else {
        stable = 1;
    }
    state[@"constant"] = @(constant);
    state[@"stable"] = @(stable);
    [UIView performWithoutAnimation:^{
        trailing.constant = constant;
    }];

    BOOL ready = hasGearAlignment || stable >= 2;
    state[@"ready"] = @(ready);
    if (!ready) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [overlay setNeedsLayout];
        });
    }
    return ready;
}

static BOOL YTKACEKeepControlsVisible(void) {
    return YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.AlwaysShowControls") ||
        YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.AlwaysShowControls");
}

static void YTKACESetHostedControlsHidden(UIView *view, BOOL hidden) {
    if ([view.accessibilityIdentifier isEqualToString:@"YTKACEOverlayControls"]) {
        BOOL visible = !hidden;
        view.userInteractionEnabled = visible;
        if (visible) {
            [view.superview setNeedsLayout];
        }
        NSTimeInterval duration = [UIView inheritedAnimationDuration];
        if (duration <= 0.0 || duration > 1.0) duration = 0.20;
        [UIView animateWithDuration:duration
                              delay:0.0
                            options:UIViewAnimationOptionBeginFromCurrentState |
                                    UIViewAnimationOptionCurveEaseInOut |
                                    UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            view.alpha = visible ? 1.0 : 0.0;
        } completion:nil];
        return;
    }
    for (UIView *subview in view.subviews) {
        YTKACESetHostedControlsHidden(subview, hidden);
    }
}

static void YTKACEUpdateHostedVisibility(UIView *receiver, BOOL visible) {
    YTKACENativeControlsVisible = visible;
    YTKACESetHostedControlsHidden(receiver, !visible);
}

static void YTKACEControlsSetOverlayVisible(UIView *receiver, SEL selector, BOOL visible) {
    visible = visible || YTKACEKeepControlsVisible();
    if (OriginalControlsSetOverlayVisible != NULL) {
        ((void (*)(id, SEL, BOOL))OriginalControlsSetOverlayVisible)(receiver, selector, visible);
    }
    YTKACEUpdateHostedVisibility(receiver, visible);
}

static void YTKACEControlsSetControlsVisible(UIView *receiver, SEL selector, BOOL visible) {
    visible = visible || YTKACEKeepControlsVisible();
    if (OriginalControlsSetControlsVisible != NULL) {
        ((void (*)(id, SEL, BOOL))OriginalControlsSetControlsVisible)(receiver, selector, visible);
    }
    YTKACEUpdateHostedVisibility(receiver, visible);
}

static void YTKACEVideoSetOverlayVisible(UIView *receiver, SEL selector, BOOL visible) {
    visible = visible || YTKACEKeepControlsVisible();
    if (OriginalVideoSetOverlayVisible != NULL) {
        ((void (*)(id, SEL, BOOL))OriginalVideoSetOverlayVisible)(receiver, selector, visible);
    }
    YTKACEUpdateHostedVisibility(receiver, visible);
}

static void YTKACEVideoSetControlsVisible(UIView *receiver, SEL selector, BOOL visible) {
    visible = visible || YTKACEKeepControlsVisible();
    if (OriginalVideoSetControlsVisible != NULL) {
        ((void (*)(id, SEL, BOOL))OriginalVideoSetControlsVisible)(receiver, selector, visible);
    }
    YTKACEUpdateHostedVisibility(receiver, visible);
}

static void YTKACEControlsSetHidden(UIView *receiver, SEL selector, BOOL hidden) {
    hidden = hidden && !YTKACEKeepControlsVisible();
    if (OriginalControlsSetHidden != NULL) {
        ((void (*)(id, SEL, BOOL))OriginalControlsSetHidden)(receiver, selector, hidden);
    }
    YTKACEUpdateHostedVisibility(receiver, !hidden);
}

static UIStackView *YTKACEStackForOverlay(UIView *overlay) {
    UIStackView *stack = objc_getAssociatedObject(overlay, YTKACEOverlayStackAssociation);
    if (stack != nil) {
        return stack;
    }

    stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.distribution = UIStackViewDistributionFill;
    // 40pt buttons 48pt apart, like YouTube's top row above it.
    stack.spacing = 8.0;
    stack.layoutMargins = UIEdgeInsetsZero;
    stack.layoutMarginsRelativeArrangement = YES;
    stack.backgroundColor = UIColor.clearColor;
    stack.alpha = YTKACENativeControlsVisible ? 1.0 : 0.0;
    stack.userInteractionEnabled = YTKACENativeControlsVisible;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.accessibilityIdentifier = @"YTKACEOverlayControls";

    [overlay addSubview:stack];
    // Right and left, not trailing and leading: where YouTube's top row sits decides the side,
    // and in a right-to-left language trailing would be the left edge.
    NSLayoutConstraint *trailing =
        [stack.rightAnchor constraintEqualToAnchor:overlay.safeAreaLayoutGuide.rightAnchor
                                          constant:-10.0];
    NSLayoutConstraint *leading =
        [stack.leftAnchor constraintEqualToAnchor:overlay.safeAreaLayoutGuide.leftAnchor
                                         constant:10.0];
    objc_setAssociatedObject(overlay, YTKACEOverlayLeadingAssociation,
                             leading, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [NSLayoutConstraint activateConstraints:@[
        trailing,
        [stack.topAnchor constraintEqualToAnchor:overlay.safeAreaLayoutGuide.topAnchor constant:50.0],
        [stack.heightAnchor constraintEqualToConstant:40.0]
    ]];
    objc_setAssociatedObject(overlay, YTKACEOverlayTrailingAssociation,
                             trailing, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(overlay,
                             YTKACEOverlayStackAssociation,
                             stack,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return stack;
}

static UIView *YTKACEPlayerBarHitTest(UIView *receiver, SEL selector, CGPoint point, UIEvent *event);
static UIView *YTKACEFullscreenActionsHitTest(UIView *receiver, SEL selector, CGPoint point, UIEvent *event);

// Spans YouTube's buttons when ours sit between them; only our buttons take taps.
@interface YTKACEPassThroughStackView : UIStackView
@end

@implementation YTKACEPassThroughStackView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}
@end

// The left column: top to bottom, starting a new column to the right when
// it runs out of height. A group (speed's three buttons) stays in one column.
// Not a UIStackView: its constraints can only make one line and would fight
// the wrapping forever. It answers the few UIStackView calls the rows get and
// places its buttons itself.
@interface YTKACEColumnStackView : UIView
@property(nonatomic, assign) CGFloat maximumHeight;
@property(nonatomic, assign) CGFloat spacing;
@property(nonatomic, assign) UILayoutConstraintAxis axis;
@property(nonatomic, assign) UIStackViewAlignment alignment;
@property(nonatomic, assign) UIStackViewDistribution distribution;
@property(nonatomic, strong) NSMutableArray<UIView *> *items;
- (NSArray<UIView *> *)arrangedSubviews;
- (void)addArrangedSubview:(UIView *)view;
- (void)insertArrangedSubview:(UIView *)view atIndex:(NSUInteger)index;
- (void)removeArrangedSubview:(UIView *)view;
- (void)setCustomSpacing:(CGFloat)spacing afterView:(UIView *)view;
- (CGFloat)customSpacingAfterView:(UIView *)view;
- (CGSize)columnSize;
@end

@implementation YTKACEColumnStackView

// Our buttons are 40pt square; text ones (quality, speed) get wider.
static CGSize YTKACEColumnButtonSize(UIView *view) {
    const CGSize intrinsic = view.intrinsicContentSize;
    const CGFloat width = intrinsic.width > 0.0 && intrinsic.width != UIViewNoIntrinsicMetric ? intrinsic.width : 40.0;
    return CGSizeMake(ceil(MAX(40.0, width)), 40.0);
}

- (NSMutableArray<UIView *> *)items {
    if (_items == nil) _items = [NSMutableArray array];
    return _items;
}

- (NSArray<UIView *> *)arrangedSubviews { return [self.items copy]; }

- (void)insertArrangedSubview:(UIView *)view atIndex:(NSUInteger)index {
    if (view == nil) return;
    [self.items removeObject:view];
    [self.items insertObject:view atIndex:MIN(index, self.items.count)];
    // placed by frame here; stack rows turn this off again when they take it
    view.translatesAutoresizingMaskIntoConstraints = YES;
    if (view.superview != self) [self addSubview:view];
    [self setNeedsLayout];
}

- (void)addArrangedSubview:(UIView *)view { [self insertArrangedSubview:view atIndex:self.items.count]; }

- (void)removeArrangedSubview:(UIView *)view {
    [self.items removeObject:view];
    [self setNeedsLayout];
}

- (void)willRemoveSubview:(UIView *)subview {
    [super willRemoveSubview:subview];
    [self.items removeObject:subview];
}

- (void)setCustomSpacing:(CGFloat)spacing afterView:(UIView *)view {}
- (CGFloat)customSpacingAfterView:(UIView *)view { return UIStackViewSpacingUseDefault; }

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}

- (NSArray<NSValue *> *)columnFrames:(CGSize *)total {
    NSMutableArray<NSArray<UIView *> *> *groups = [NSMutableArray array];
    id current = nil;
    for (UIView *view in self.items) {
        if (view.hidden) continue;
        id group = objc_getAssociatedObject(view, (__bridge const void *)YTKACEColumnStackView.class) ?: view;
        if (groups.count == 0 || ![group isEqual:current]) {
            [groups addObject:@[view]];
            current = group;
        } else {
            groups[groups.count - 1] = [groups.lastObject arrayByAddingObject:view];
        }
    }
    const CGFloat limit = self.maximumHeight > 0.0 ? self.maximumHeight : CGFLOAT_MAX;
    // Each group goes in the first column with room for it, so a short
    // button fills the gap under a group that had to start a new column.
    NSMutableArray<NSMutableArray<NSArray<UIView *> *> *> *columns = [NSMutableArray array];
    NSMutableArray<NSNumber *> *used = [NSMutableArray array];
    for (NSArray<UIView *> *group in groups) {
        CGFloat groupHeight = 0.0;
        for (UIView *view in group) groupHeight += YTKACEColumnButtonSize(view).height + (groupHeight > 0.0 ? self.spacing : 0.0);
        NSUInteger target = NSNotFound;
        for (NSUInteger index = 0; index < columns.count; index++) {
            if (used[index].doubleValue + self.spacing + groupHeight <= limit) { target = index; break; }
        }
        if (target == NSNotFound) {
            [columns addObject:[NSMutableArray array]];
            [used addObject:@(-self.spacing)];
            target = columns.count - 1;
        }
        [columns[target] addObject:group];
        used[target] = @(used[target].doubleValue + self.spacing + groupHeight);
    }
    // Frames in the views' own order.
    NSMapTable<UIView *, NSValue *> *placed = [NSMapTable strongToStrongObjectsMapTable];
    CGFloat x = 0.0, height = 0.0;
    for (NSArray<NSArray<UIView *> *> *column in columns) {
        CGFloat columnWidth = 0.0;
        for (NSArray<UIView *> *group in column) {
            for (UIView *view in group) columnWidth = MAX(columnWidth, YTKACEColumnButtonSize(view).width);
        }
        CGFloat y = 0.0;
        for (NSArray<UIView *> *group in column) {
            for (UIView *view in group) {
                const CGSize size = YTKACEColumnButtonSize(view);
                [placed setObject:[NSValue valueWithCGRect:CGRectMake(x + round((columnWidth - size.width) * 0.5), y,
                                                                      size.width, size.height)] forKey:view];
                y += size.height + self.spacing;
            }
        }
        height = MAX(height, y - self.spacing);
        x += columnWidth + self.spacing;
    }
    NSMutableArray<NSValue *> *frames = [NSMutableArray array];
    for (NSArray<UIView *> *group in groups) {
        for (UIView *view in group) [frames addObject:[placed objectForKey:view]];
    }
    if (total != NULL) *total = CGSizeMake(columns.count == 0 ? 0.0 : x - self.spacing, height);
    return frames;
}

- (CGSize)columnSize {
    CGSize size = CGSizeZero;
    [self columnFrames:&size];
    return size;
}

- (CGSize)systemLayoutSizeFittingSize:(CGSize)target {
    return [self columnSize];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    NSArray<NSValue *> *frames = [self columnFrames:NULL];
    NSUInteger index = 0;
    for (UIView *view in self.items) {
        if (view.hidden || index >= frames.count) continue;
        const CGRect frame = frames[index++].CGRectValue;
        if (!CGRectEqualToRect(view.frame, frame)) view.frame = frame;
    }
}

@end

static UIStackView *YTKACENewZoneStackOfClass(UIView *overlay, Class cls) {
    UIStackView *stack = [cls new];
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.distribution = UIStackViewDistributionFill;
    stack.spacing = 7.0;
    stack.backgroundColor = UIColor.clearColor;
    stack.alpha = YTKACENativeControlsVisible ? 1.0 : 0.0;
    stack.userInteractionEnabled = YTKACENativeControlsVisible;
    stack.translatesAutoresizingMaskIntoConstraints = YES;
    stack.accessibilityIdentifier = @"YTKACEOverlayControls";
    stack.hidden = YES;
    [overlay addSubview:stack];
    return stack;
}

static UIStackView *YTKACENewZoneStack(UIView *overlay) {
    return YTKACENewZoneStackOfClass(overlay, UIStackView.class);
}

// One row per zone: the old row under YouTube's buttons, plus one placed in
// YouTube's top row and one next to the fullscreen button.
// Buttons put in the ⋯ menu are still made, in a stack that never shows;
// the menu's rows tap them.
static NSHashTable<UIStackView *> *YTKACEMenuStacks;

NSArray<UIButton *> *YTKACEOverlayMenuButtons(void) {
    for (UIStackView *stack in YTKACEMenuStacks.allObjects) {
        if (stack.window == nil) continue;
        NSMutableArray<UIButton *> *buttons = [NSMutableArray array];
        for (UIView *view in stack.arrangedSubviews) {
            if ([view isKindOfClass:UIButton.class] && !view.hidden) [buttons addObject:(UIButton *)view];
        }
        return buttons;
    }
    return @[];
}

static NSDictionary<NSString *, UIStackView *> *YTKACEZoneStacks(UIView *overlay) {
    NSDictionary *stacks = objc_getAssociatedObject(overlay, YTKACEOverlayZoneStacksAssociation);
    if (stacks != nil) return stacks;
    stacks = @{
        YTKACEOverlayZoneBelow: YTKACEStackForOverlay(overlay),
        YTKACEOverlayZoneTop: YTKACENewZoneStackOfClass(overlay, YTKACEPassThroughStackView.class),
        YTKACEOverlayZoneBottom: YTKACENewZoneStack(overlay),
        YTKACEOverlayZoneFullscreen: YTKACENewZoneStackOfClass(overlay, YTKACEPassThroughStackView.class),
        YTKACEOverlayZoneLeft: YTKACENewZoneStackOfClass(overlay, YTKACEColumnStackView.class),
        YTKACEOverlayZoneMenu: YTKACENewZoneStack(overlay)
    };
    // The bottom row keeps the button editor's order in right-to-left languages too: YouTube
    // doesn't mirror the player's bottom row, so speed stays − 1x + and PiP after it. The rows
    // YouTube does mirror (the top row and the fullscreen bar) follow the language.
    ((UIView *)stacks[YTKACEOverlayZoneBottom]).semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;
    // Laid out left to right over its gaps; a mirrored pill gets the groups in reverse instead.
    ((UIView *)stacks[YTKACEOverlayZoneFullscreen]).semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;
    if (YTKACEMenuStacks == nil) YTKACEMenuStacks = [NSHashTable weakObjectsHashTable];
    [YTKACEMenuStacks addObject:stacks[YTKACEOverlayZoneMenu]];
    if (YTKACEFullscreenStacks == nil) {
        YTKACEFullscreenStacks = [NSHashTable weakObjectsHashTable];
        YTKACEInstallInstanceHook(@"YTFullscreenActionsView", @"hitTest:withEvent:",
                                  (IMP)YTKACEFullscreenActionsHitTest, &OriginalFullscreenActionsHitTest);
    }
    ((UIStackView *)stacks[YTKACEOverlayZoneTop]).spacing = 8.0;
    UIStackView *left = stacks[YTKACEOverlayZoneLeft];
    left.axis = UILayoutConstraintAxisVertical;
    left.spacing = 8.0;
    [YTKACEFullscreenStacks addObject:stacks[YTKACEOverlayZoneFullscreen]];
    if (YTKACEBottomStacks == nil) {
        YTKACEBottomStacks = [NSHashTable weakObjectsHashTable];
        YTKACEInstallInstanceHook(@"YTInlinePlayerBarContainerView", @"hitTest:withEvent:",
                                  (IMP)YTKACEPlayerBarHitTest, &OriginalPlayerBarHitTest);
    }
    [YTKACEBottomStacks addObject:stacks[YTKACEOverlayZoneBottom]];
    objc_setAssociatedObject(overlay, YTKACEOverlayZoneStacksAssociation, stacks,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    for (UIStackView *row in stacks.allValues) {
        objc_setAssociatedObject(row, YTKACEOverlayOwnerAssociation, overlay, OBJC_ASSOCIATION_ASSIGN);
    }
    return stacks;
}

// YouTube's player bar sits over the controls overlay and takes touches
// there; hand taps on our bottom row back to our buttons.
static UIView *YTKACEPlayerBarHitTest(UIView *receiver, SEL selector, CGPoint point, UIEvent *event) {
    for (UIStackView *stack in YTKACEBottomStacks.allObjects) {
        if (stack.hidden || stack.alpha < 0.05 || !stack.userInteractionEnabled || stack.window != receiver.window) continue;
        UIView *hit = [stack hitTest:[receiver convertPoint:point toView:stack] withEvent:event];
        if (hit != nil && hit != stack) return hit;
    }
    return ((UIView *(*)(id, SEL, CGPoint, UIEvent *))OriginalPlayerBarHitTest)(receiver, selector, point, event);
}

// YouTube's fullscreen bar can sit over our row there; hand taps on it back.
static UIView *YTKACEFullscreenActionsHitTest(UIView *receiver, SEL selector, CGPoint point, UIEvent *event) {
    for (UIStackView *stack in YTKACEFullscreenStacks.allObjects) {
        if (stack.hidden || stack.alpha < 0.05 || !stack.userInteractionEnabled || stack.window != receiver.window) continue;
        UIView *hit = [stack hitTest:[receiver convertPoint:point toView:stack] withEvent:event];
        if (hit != nil && hit != stack) return hit;
    }
    return OriginalFullscreenActionsHitTest != NULL
        ? ((UIView *(*)(id, SEL, CGPoint, UIEvent *))OriginalFullscreenActionsHitTest)(receiver, selector, point, event)
        : nil;
}

static BOOL YTKACEStackHasVisibleButton(UIStackView *stack) {
    for (UIView *view in stack.arrangedSubviews) {
        if (!view.hidden) return YES;
    }
    return NO;
}

// Keep each row in the saved left-to-right order. A group can have more than
// one button (speed has three); those keep their own order.
extern BOOL YTKACEFullscreenPillMirrored(void);

static void YTKACESortZoneStack(UIStackView *stack, NSString *zone) {
    NSArray<NSString *> *order = YTKACEOverlayZoneOrder(zone);
    // In YouTube's mirrored fullscreen pill our groups' gaps run from the right, so the groups
    // go in from the other end; each group's own buttons keep their order (− 1x +).
    if ([zone isEqualToString:YTKACEOverlayZoneFullscreen] && YTKACEFullscreenPillMirrored()) {
        order = order.reverseObjectEnumerator.allObjects;
    }
    NSArray<UIView *> *current = stack.arrangedSubviews;
    // Within a group: the order the buttons were made in, flipped in the left
    // column so it reads + 1x - from the top.
    const BOOL column = [zone isEqualToString:YTKACEOverlayZoneLeft];
    NSArray<UIView *> *sorted = [current sortedArrayWithOptions:NSSortStable
                                                usingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        NSUInteger left = [order indexOfObject:objc_getAssociatedObject(a, YTKACEOverlayGroupAssociation) ?: @""];
        NSUInteger right = [order indexOfObject:objc_getAssociatedObject(b, YTKACEOverlayGroupAssociation) ?: @""];
        if (left != right) return left < right ? NSOrderedAscending : NSOrderedDescending;
        NSUInteger madeA = [objc_getAssociatedObject(a, YTKACEOverlayMadeAssociation) unsignedIntegerValue];
        NSUInteger madeB = [objc_getAssociatedObject(b, YTKACEOverlayMadeAssociation) unsignedIntegerValue];
        if (madeA == madeB) return NSOrderedSame;
        return (madeA < madeB) != column ? NSOrderedAscending : NSOrderedDescending;
    }];
    for (UIView *view in sorted) {
        objc_setAssociatedObject(view, (__bridge const void *)YTKACEColumnStackView.class,
                                 objc_getAssociatedObject(view, YTKACEOverlayGroupAssociation), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if ([sorted isEqualToArray:current]) return;
    for (NSUInteger index = 0; index < sorted.count; index++) {
        [stack removeArrangedSubview:sorted[index]];
        [stack insertArrangedSubview:sorted[index] atIndex:index];
    }
}

static BOOL YTKACEViewShown(UIView *view) {
    for (UIView *current = view; current != nil; current = current.superview) {
        if (current.hidden || current.alpha < 0.05) return NO;
    }
    return !CGRectIsEmpty(view.bounds);
}

// Leftmost of YouTube's buttons in the top row, found from the gear.
static void YTKACEFindTopRowEdge(UIView *view, UIView *overlay, NSArray<UIView *> *excluded,
                                 CGFloat rowY, CGFloat *minX) {
    if (view.hidden || view.alpha < 0.05 || [excluded containsObject:view]) return;
    NSString *name = NSStringFromClass(view.class);
    if ([view isKindOfClass:UIControl.class] || [name containsString:@"Button"] ||
        [name containsString:@"Switch"] || [name containsString:@"Toggle"]) {
        CGRect frame = [view convertRect:view.bounds toView:overlay];
        if (CGRectGetWidth(frame) > 4.0 && CGRectGetWidth(frame) < 120.0 &&
            fabs(CGRectGetMidY(frame) - rowY) < 14.0 &&
            CGRectGetMidX(frame) > CGRectGetWidth(overlay.bounds) * 0.4 &&
            YTKACEViewShown(view)) {
            *minX = MIN(*minX, CGRectGetMinX(frame));
        }
    }
    for (UIView *subview in view.subviews) {
        YTKACEFindTopRowEdge(subview, overlay, excluded, rowY, minX);
    }
}

// The enter or exit fullscreen button. Its YTEnterExitFullscreenButtonView
// wrapper can sit at alpha 0 while the button inside is shown, and there can
// be more than one; prefer the one on screen, else one that is fading in.
static void YTKACECollectFullscreenButtons(UIView *view, NSMutableArray<UIView *> *found) {
    if (view.hidden) return;
    NSString *identifier = view.accessibilityIdentifier;
    if ([identifier isEqualToString:@"id.player.watch.fullscreen.button"] ||
        [identifier isEqualToString:@"id.player.watch.exit_fullscreen.button"]) {
        [found addObject:view];
        return;
    }
    for (UIView *subview in view.subviews) YTKACECollectFullscreenButtons(subview, found);
}

static UIView *YTKACEFullscreenAnchor(UIView *root) {
    NSMutableArray<UIView *> *found = [NSMutableArray array];
    YTKACECollectFullscreenButtons(root, found);
    for (UIView *view in found) if (YTKACEViewShown(view)) return view;
    for (UIView *view in found) {
        BOOL hidden = NO;
        for (UIView *current = view; current != nil; current = current.superview) hidden = hidden || current.hidden;
        if (!hidden && view.window != nil && !CGRectIsEmpty(view.bounds)) return view;
    }
    return nil;
}

// right and centerY are in the coordinates of the row's own superview.
static void YTKACEPlaceZoneStack(UIStackView *stack, UIView *overlay, CGFloat right, CGFloat centerY) {
    CGSize size = [stack systemLayoutSizeFittingSize:UILayoutFittingCompressedSize];
    size.height = 40.0;
    const CGFloat minimum = stack.superview == overlay
        ? CGRectGetMinX(overlay.safeAreaLayoutGuide.layoutFrame) + 8.0 : 8.0;
    const CGFloat left = MAX(minimum, right - size.width);
    CGRect frame = CGRectMake(left, round(centerY - size.height * 0.5), right - left, size.height);
    if (!CGRectEqualToRect(stack.frame, frame)) {
        [UIView performWithoutAnimation:^{
            stack.frame = frame;
            [stack layoutIfNeeded];
        }];
    }
    objc_setAssociatedObject(stack, YTKACEOverlayPlacedAssociation,
                             [NSValue valueWithCGSize:overlay.bounds.size], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// YouTube's buttons can't be found while they fade out; keep the last spot
// so our row fades with them instead of vanishing first. A spot from another
// player size (rotation, fullscreen) is stale.
static BOOL YTKACEZoneStackWasPlaced(UIStackView *stack, UIView *overlay) {
    NSValue *size = objc_getAssociatedObject(stack, YTKACEOverlayPlacedAssociation);
    return size != nil && CGSizeEqualToSize(size.CGSizeValue, overlay.bounds.size);
}

// YouTube's top-right buttons in the saved order. YouTube lays them out right
// to left in one container, skipping hidden ones; this keeps its right edge
// and spacing and only changes which button sits where.
static UIView *YTKACEFindIdentified(UIView *view, NSString *identifier, NSArray<UIView *> *skip, int depth) {
    if (depth > 8 || [skip containsObject:view]) return nil;
    if ([view.accessibilityIdentifier isEqualToString:identifier]) return view;
    for (UIView *subview in view.subviews) {
        UIView *found = YTKACEFindIdentified(subview, identifier, skip, depth + 1);
        if (found != nil) return found;
    }
    return nil;
}

// A row's visible buttons by group (speed has three buttons in one group):
// each group's id, total width and last button.
static void YTKACEStackGroups(UIStackView *stack, NSMutableArray<NSString *> *names,
                              NSMutableArray<NSNumber *> *widths, NSMutableArray<UIView *> *lastViews) {
    NSString *current = nil;
    for (UIView *view in stack.arrangedSubviews) {
        if (view.hidden) continue;
        NSString *group = objc_getAssociatedObject(view, YTKACEOverlayGroupAssociation) ?: @"";
        // The row can squeeze a button; a text one's own width is its title's.
        const CGFloat width = ceil(MAX([view systemLayoutSizeFittingSize:UILayoutFittingCompressedSize].width,
                                       view.intrinsicContentSize.width));
        if (current != nil && [group isEqualToString:current]) {
            widths[widths.count - 1] = @(widths.lastObject.doubleValue + stack.spacing + width);
            lastViews[lastViews.count - 1] = view;
        } else {
            current = group;
            [names addObject:group];
            [widths addObject:@(width)];
            [lastViews addObject:view];
        }
    }
}

// Spreads a row's groups over slots (rects in the row's superview with 4pt
// of padding each side) using custom spacing between groups, so one row can
// sit among YouTube's buttons. Returns the row's frame. No slots: normal spacing.
static CGRect YTKACESpreadStackOverSlots(UIStackView *stack, NSArray<NSValue *> *slots,
                                         NSArray<NSNumber *> *widths, NSArray<UIView *> *lastViews) {
    NSMapTable<UIView *, NSNumber *> *spacing = [NSMapTable strongToStrongObjectsMapTable];
    for (NSUInteger index = 0; index + 1 < slots.count; index++) {
        const CGFloat gap = CGRectGetMinX(slots[index + 1].CGRectValue) - CGRectGetMinX(slots[index].CGRectValue) -
            widths[index].doubleValue;
        [spacing setObject:@(MAX(0.0, round(gap))) forKey:lastViews[index]];
    }
    for (UIView *view in stack.arrangedSubviews) {
        const CGFloat want = [spacing objectForKey:view] != nil ? [spacing objectForKey:view].doubleValue
                                                                : UIStackViewSpacingUseDefault;
        if ([stack customSpacingAfterView:view] != want) [stack setCustomSpacing:want afterView:view];
    }
    if (slots.count == 0) return CGRectZero;
    const CGRect first = slots.firstObject.CGRectValue;
    const CGFloat left = CGRectGetMinX(first) + 4.0;
    return CGRectMake(round(left), round(CGRectGetMidY(first) - 20.0),
                      ceil(CGRectGetMaxX(slots.lastObject.CGRectValue) - 4.0 - left), 40.0);
}

static void YTKACESetStackFrame(UIStackView *stack, CGRect frame) {
    if (!CGRectEqualToRect(stack.frame, frame)) {
        [UIView performWithoutAnimation:^{
            stack.frame = frame;
            [stack layoutIfNeeded];
        }];
    } else {
        [stack layoutIfNeeded];
    }
}


// YouTube puts its top buttons back in its own spots whenever it lays the
// row out (controls showing, fullscreen), a frame before our layout runs.
// A moved button is pinned: its frame setters keep our spot, kept as an
// inset from the row's right edge since YouTube lays the row out from there.
static const void *YTKACETopPinAssociation = &YTKACETopPinAssociation;
static const void *YTKACETopMetricsAssociation = &YTKACETopMetricsAssociation;
static NSHashTable<UIView *> *YTKACEPinnedTopItems;
typedef struct { Class cls; IMP frame; IMP center; } YTKACEPinHook;
static YTKACEPinHook YTKACEPinHooks[8];
static int YTKACEPinHookCount;

static IMP YTKACEPinOriginal(id view, BOOL center) {
    for (Class cls = object_getClass(view); cls != Nil; cls = class_getSuperclass(cls)) {
        for (int index = 0; index < YTKACEPinHookCount; index++) {
            if (YTKACEPinHooks[index].cls == cls) return center ? YTKACEPinHooks[index].center : YTKACEPinHooks[index].frame;
        }
    }
    return NULL;
}

static BOOL YTKACEPinnedX(UIView *view, CGFloat width, CGFloat *x) {
    NSValue *pin = objc_getAssociatedObject(view, YTKACETopPinAssociation);
    if (pin == nil || view.superview == nil) return NO;
    const CGPoint value = pin.CGPointValue;
    if (fabs(width - value.y) > 0.5) return NO;
    *x = CGRectGetWidth(view.superview.bounds) - value.x - width;
    return YES;
}

static void YTKACEPinnedSetFrame(UIView *view, SEL selector, CGRect frame) {
    CGFloat x;
    if (YTKACEPinnedX(view, CGRectGetWidth(frame), &x)) frame.origin.x = x;
    IMP original = YTKACEPinOriginal(view, NO);
    if (original != NULL) ((void (*)(id, SEL, CGRect))original)(view, selector, frame);
}

static void YTKACEPinnedSetCenter(UIView *view, SEL selector, CGPoint center) {
    CGFloat x;
    const CGFloat width = CGRectGetWidth(view.bounds);
    if (YTKACEPinnedX(view, width, &x)) center.x = x + width * 0.5;
    IMP original = YTKACEPinOriginal(view, YES);
    if (original != NULL) ((void (*)(id, SEL, CGPoint))original)(view, selector, center);
}

// The row stays as wide as YouTube made it, so a button moved past its edge is
// drawn there but iOS gives it no taps. The overlay the row is in hands them over.
static NSMutableDictionary<NSString *, NSValue *> *YTKACETopRowHitOriginals;

static UIView *YTKACETopRowOverlayHitTest(UIView *overlay, SEL selector, CGPoint point, UIEvent *event) {
    if (!overlay.hidden && overlay.alpha > 0.05 && overlay.userInteractionEnabled) {
        for (UIView *item in YTKACEPinnedTopItems.allObjects) {
            UIView *row = item.superview;
            if (row.superview != overlay || row.hidden || row.alpha < 0.05 || !row.userInteractionEnabled ||
                item.hidden || item.alpha < 0.05) continue;
            const CGPoint inRow = [overlay convertPoint:point toView:row];
            if (CGRectContainsPoint(row.bounds, inRow) || !CGRectContainsPoint(item.frame, inRow)) continue;
            UIView *hit = [item hitTest:[overlay convertPoint:point toView:item] withEvent:event];
            if (hit != nil) return hit;
        }
    }
    for (Class cls = object_getClass(overlay); cls != Nil; cls = class_getSuperclass(cls)) {
        IMP original = (IMP)YTKACETopRowHitOriginals[NSStringFromClass(cls)].pointerValue;
        if (original != NULL) return ((UIView *(*)(id, SEL, CGPoint, UIEvent *))original)(overlay, selector, point, event);
    }
    return nil;
}

static void YTKACEHandOverTopRowTaps(UIView *overlay) {
    Class cls = object_getClass(overlay);
    if (overlay == nil || cls == UIView.class) return;
    NSString *name = NSStringFromClass(cls);
    if (YTKACETopRowHitOriginals == nil) YTKACETopRowHitOriginals = [NSMutableDictionary dictionary];
    if (YTKACETopRowHitOriginals[name] != nil) return;
    Method method = class_getInstanceMethod(cls, @selector(hitTest:withEvent:));
    if (method == NULL) return;
    // Stored before hooking: a touch must always find it.
    YTKACETopRowHitOriginals[name] = [NSValue valueWithPointer:(const void *)method_getImplementation(method)];
    IMP original = NULL;
    if (YTKACEInstallInstanceHook(name, @"hitTest:withEvent:", (IMP)YTKACETopRowOverlayHitTest, &original) && original != NULL) {
        YTKACETopRowHitOriginals[name] = [NSValue valueWithPointer:(const void *)original];
    }
}

static void YTKACEPinTopItem(UIView *item, CGFloat x) {
    Class cls = object_getClass(item);
    BOOL hooked = NO;
    for (int index = 0; index < YTKACEPinHookCount; index++) hooked = hooked || YTKACEPinHooks[index].cls == cls;
    if (!hooked) {
        if (YTKACEPinHookCount >= 8) return;
        YTKACEPinHook *hook = &YTKACEPinHooks[YTKACEPinHookCount];
        NSString *name = NSStringFromClass(cls);
        if (!YTKACEInstallInstanceHook(name, @"setFrame:", (IMP)YTKACEPinnedSetFrame, &hook->frame) ||
            !YTKACEInstallInstanceHook(name, @"setCenter:", (IMP)YTKACEPinnedSetCenter, &hook->center)) return;
        hook->cls = cls;
        YTKACEPinHookCount++;
    }
    if (YTKACEPinnedTopItems == nil) YTKACEPinnedTopItems = [NSHashTable weakObjectsHashTable];
    [YTKACEPinnedTopItems addObject:item];
    YTKACEHandOverTopRowTaps(item.superview.superview);
    const CGFloat width = CGRectGetWidth(item.frame);
    objc_setAssociatedObject(item, YTKACETopPinAssociation,
                             [NSValue valueWithCGPoint:CGPointMake(CGRectGetWidth(item.superview.bounds) - x - width, width)],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void YTKACEUnpinTopItem(UIView *item) {
    if (objc_getAssociatedObject(item, YTKACETopPinAssociation) == nil) return;
    objc_setAssociatedObject(item, YTKACETopPinAssociation, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [YTKACEPinnedTopItems removeObject:item];
    [item.superview setNeedsLayout];
    [item.superview.superview setNeedsLayout];
}

static void YTKACEUnpinTopRow(UIView *overlay) {
    for (UIView *item in YTKACEPinnedTopItems.allObjects) {
        if ([item isDescendantOfView:overlay]) YTKACEUnpinTopItem(item);
    }
}

static void YTKACEMoveNativeTopItem(UIView *item, UIView *container, NSArray<UIView *> *items, CGFloat x) {
    const CGRect old = item.frame;
    CGRect frame = old;
    frame.origin.x = x;
    // Hidden views YouTube stacked on the same spot move along.
    for (UIView *sibling in container.subviews) {
        if (sibling == item || [items containsObject:sibling]) continue;
        if (fabs(CGRectGetMinX(sibling.frame) - CGRectGetMinX(old)) < 0.5 &&
            fabs(CGRectGetMinY(sibling.frame) - CGRectGetMinY(old)) < 0.5 && (sibling.hidden || sibling.alpha < 0.05)) {
            CGRect moved = sibling.frame;
            moved.origin.x = frame.origin.x;
            [UIView performWithoutAnimation:^{ sibling.frame = moved; }];
        }
    }
    // Not animated along with the controls fading in.
    YTKACEPinTopItem(item, x);
    [UIView performWithoutAnimation:^{ item.frame = frame; }];
}

// With some of YTKACE's top buttons saved between YouTube's, YouTube's are
// spaced out to leave a slot for each, and the slots are kept on the row for
// YTKACELayoutTopStack.
static void YTKACEOrderNativeTopRow(UIView *overlay, NSArray<UIView *> *skip, UIStackView *top) {
    NSArray<NSString *> *order = YTKACENativeTopOrder();
    NSArray<NSString *> *stored = YTKACETopRowOrder();
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSMutableArray<NSNumber *> *widths = [NSMutableArray array];
    NSMutableArray<UIView *> *lastViews = [NSMutableArray array];
    YTKACEStackGroups(top, names, widths, lastViews);
    BOOL mixed = NO, seenNative = NO;
    for (NSString *name in stored) {
        if ([order containsObject:name]) seenNative = YES;
        else if (seenNative && [names containsObject:name]) mixed = YES;
    }
    if (!mixed) objc_setAssociatedObject(top, YTKACETopSlotsAssociation, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!mixed && [order isEqualToArray:YTKACENativeTopDefaultOrder()]) {
        YTKACEUnpinTopRow(overlay);
        return;
    }
    NSDictionary *identifiers = YTKACENativeTopIdentifiers();
    UIView *container = nil;
    NSMutableDictionary<NSString *, UIView *> *items = [NSMutableDictionary dictionary];
    for (NSString *name in order) {
        UIView *view = YTKACEFindIdentified(overlay, identifiers[name], skip, 0);
        if (view == nil) continue;
        // The container's direct child holding this button.
        UIView *item = view;
        while (item.superview != nil && item.superview != overlay && item.superview.superview != overlay) {
            item = item.superview;
        }
        if (item.superview == overlay) continue;
        if (container == nil) container = item.superview;
        if (item.superview != container) {
            objc_setAssociatedObject(top, YTKACETopSlotsAssociation, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            YTKACEUnpinTopRow(overlay);
            return;
        }
        items[name] = item;
    }
    NSMutableArray<UIView *> *visible = [NSMutableArray array];
    for (NSString *name in order) {
        UIView *item = items[name];
        if (item != nil && !item.hidden && item.alpha > 0.05 && YTKACEViewShown(item)) [visible addObject:item];
    }
    // Faded out: keep every spot as it is.
    if (visible.count == 0) return;
    for (UIView *item in items.allValues) {
        if (![visible containsObject:item]) YTKACEUnpinTopItem(item);
    }
    if (!mixed && visible.count < 2) return;
    // A right-to-left language mirrors YouTube's row (it sits on the left): the saved order is
    // mirrored too, like YouTube mirrors its own, so the editor's edge button stays at the edge.
    const BOOL mirrored = CGRectGetMidX([container convertRect:container.bounds toView:overlay]) <
        CGRectGetMidX(overlay.bounds) * 0.6;
    if (mirrored && mixed) {
        objc_setAssociatedObject(top, YTKACETopSlotsAssociation, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        mixed = NO;
    }
    if (mirrored) visible = [[visible reverseObjectEnumerator].allObjects mutableCopy];
    NSArray<UIView *> *byX = [visible sortedArrayUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        return [@(CGRectGetMinX(a.frame)) compare:@(CGRectGetMinX(b.frame))];
    }];
    // Already in place, unless slots have to be made.
    if (!mixed && [byX isEqualToArray:visible]) return;
    // YouTube's right edge and gap, measured while nothing is pinned (pinned
    // spots are ours) and kept as an inset from the row's right edge.
    BOOL pinned = NO;
    for (UIView *item in visible) pinned = pinned || objc_getAssociatedObject(item, YTKACETopPinAssociation) != nil;
    NSValue *metrics = objc_getAssociatedObject(container, YTKACETopMetricsAssociation);
    if (!pinned || metrics == nil) {
        CGFloat maxX = 0.0;
        for (UIView *item in visible) maxX = MAX(maxX, CGRectGetMaxX(item.frame));
        NSMutableArray<NSNumber *> *gaps = [NSMutableArray array];
        for (NSUInteger index = 1; index < byX.count; index++) {
            [gaps addObject:@(CGRectGetMinX(byX[index].frame) - CGRectGetMaxX(byX[index - 1].frame))];
        }
        [gaps sortUsingSelector:@selector(compare:)];
        const CGFloat measured = gaps.count != 0 ? MAX(0.0, gaps[gaps.count / 2].doubleValue) : 24.0;
        metrics = [NSValue valueWithCGPoint:CGPointMake(CGRectGetWidth(container.bounds) - maxX, measured)];
        objc_setAssociatedObject(container, YTKACETopMetricsAssociation, metrics, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    CGFloat right = CGRectGetWidth(container.bounds) - metrics.CGPointValue.x;
    const CGFloat gap = metrics.CGPointValue.y;
    if (!mixed) {
        for (UIView *item in visible.reverseObjectEnumerator) {
            YTKACEMoveNativeTopItem(item, container, items.allValues, right - CGRectGetWidth(item.frame));
            right = CGRectGetMinX(item.frame) - gap;
        }
        return;
    }
    // Left to right: ours the order doesn't name first, then the saved order.
    NSMutableArray *sequence = [NSMutableArray array];
    for (NSString *name in names) {
        if (![stored containsObject:name]) [sequence addObject:name];
    }
    for (NSString *name in stored) {
        if ([names containsObject:name] || [visible containsObject:items[name] ?: (id)NSNull.null]) {
            if (![sequence containsObject:name]) [sequence addObject:name];
        }
    }
    for (NSString *name in order) {
        if ([visible containsObject:items[name] ?: (id)NSNull.null] && ![sequence containsObject:name]) [sequence addObject:name];
    }
    const CGFloat midY = CGRectGetMidY(visible.firstObject.frame);
    NSMutableDictionary<NSString *, NSValue *> *slotByName = [NSMutableDictionary dictionary];
    for (NSString *name in sequence.reverseObjectEnumerator) {
        UIView *item = items[name];
        if (item != nil) {
            YTKACEMoveNativeTopItem(item, container, items.allValues, right - CGRectGetWidth(item.frame));
            right = CGRectGetMinX(item.frame) - gap;
            continue;
        }
        // YouTube spaces its icons, not its tap areas: our buttons pad their
        // icon by 8pt a side, so that padding sits in YouTube's gap.
        const CGFloat width = widths[[names indexOfObject:name]].doubleValue;
        const CGFloat cell = MAX(0.0, width - 16.0);
        const CGRect slot = CGRectMake(right - cell - 8.0 - 4.0, midY - 20.0, width + 8.0, 40.0);
        slotByName[name] = [NSValue valueWithCGRect:[container convertRect:slot toView:overlay]];
        right -= cell + gap;
    }
    NSMutableArray<NSValue *> *slots = [NSMutableArray array];
    for (NSString *name in names) {
        NSValue *slot = slotByName[name];
        // The row's own order has to match the saved one.
        if (slot == nil || (slots.count != 0 && CGRectGetMinX(slot.CGRectValue) <= CGRectGetMinX(slots.lastObject.CGRectValue))) {
            objc_setAssociatedObject(top, YTKACETopSlotsAssociation, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return;
        }
        [slots addObject:slot];
    }
    objc_setAssociatedObject(top, YTKACETopSlotsAssociation, @[slots, widths, lastViews], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// The gap YouTube leaves between its top buttons (24pt on iPhone and iPad).
static CGFloat YTKACENativeTopGap(UIView *overlay, NSArray<UIView *> *skip) {
    NSMutableArray<NSValue *> *frames = [NSMutableArray array];
    for (NSString *identifier in YTKACENativeTopIdentifiers().allValues) {
        UIView *view = YTKACEFindIdentified(overlay, identifier, skip, 0);
        if (view == nil || !YTKACEViewShown(view)) continue;
        // The row's own child holding it, as the row lays those out.
        UIView *item = view;
        while (item.superview != nil && item.superview != overlay && item.superview.superview != overlay) item = item.superview;
        [frames addObject:[NSValue valueWithCGRect:[item convertRect:item.bounds toView:overlay]]];
    }
    [frames sortUsingComparator:^NSComparisonResult(NSValue *a, NSValue *b) {
        return [@(CGRectGetMinX(a.CGRectValue)) compare:@(CGRectGetMinX(b.CGRectValue))];
    }];
    NSMutableArray<NSNumber *> *gaps = [NSMutableArray array];
    for (NSUInteger index = 1; index < frames.count; index++) {
        const CGFloat gap = CGRectGetMinX(frames[index].CGRectValue) - CGRectGetMaxX(frames[index - 1].CGRectValue);
        if (gap > 0.0) [gaps addObject:@(gap)];
    }
    if (gaps.count == 0) return 24.0;
    [gaps sortUsingSelector:@selector(compare:)];
    return gaps[gaps.count / 2].doubleValue;
}

// YouTube sizes the video title to stop at its own top buttons. With
// buttons moved or ours added it runs under them; a mask ends it short of
// the leftmost button in the row.
static void YTKACEClipTitle(UIView *overlay, BOOL changed) {
    UIView *gear = YTKACEOverflowControl(overlay);
    if (gear == nil || !YTKACEViewShown(gear)) return;
    const CGFloat rowY = CGRectGetMidY([gear convertRect:gear.bounds toView:overlay]);
    CGFloat edge = CGRectGetMinX([gear convertRect:gear.bounds toView:overlay]);
    YTKACEFindTopRowEdge(overlay, overlay, @[], rowY, &edge);
    Class controls = NSClassFromString(@"YTMainAppControlsOverlayView");
    UIView *host = gear.superview;
    while (host != nil && controls != Nil && ![host isKindOfClass:controls]) host = host.superview;
    if (host == nil) return;
    for (UIView *view in host.subviews) {
        if (![NSStringFromClass(view.class) isEqualToString:@"_ASDisplayView"]) continue;
        const CGRect frame = [view convertRect:view.bounds toView:overlay];
        if (CGRectGetMinX(frame) > CGRectGetWidth(overlay.bounds) * 0.3 || CGRectGetWidth(frame) < 100.0 ||
            CGRectGetMinY(frame) > rowY || CGRectGetMaxY(frame) < rowY) continue;
        const CGFloat limit = edge - 8.0 - CGRectGetMinX(frame);
        CALayer *mask = view.layer.mask;
        if (!changed || limit >= CGRectGetWidth(frame)) {
            if (mask != nil && [mask.name isEqualToString:@"YTKACETitleClip"]) view.layer.mask = nil;
            continue;
        }
        if (mask != nil && ![mask.name isEqualToString:@"YTKACETitleClip"]) continue;
        // Fades out over the last 24pt instead of cutting a letter in half.
        if (mask == nil) {
            CAGradientLayer *fade = [CAGradientLayer layer];
            fade.name = @"YTKACETitleClip";
            fade.startPoint = CGPointMake(0.0, 0.5);
            fade.endPoint = CGPointMake(1.0, 0.5);
            fade.colors = @[(id)UIColor.blackColor.CGColor, (id)UIColor.blackColor.CGColor, (id)UIColor.clearColor.CGColor];
            mask = fade;
            view.layer.mask = mask;
        }
        const CGFloat width = MAX(1.0, limit) + 200.0;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        mask.frame = CGRectMake(-200.0, -200.0, width, CGRectGetHeight(view.bounds) + 400.0);
        if ([mask isKindOfClass:CAGradientLayer.class]) {
            ((CAGradientLayer *)mask).locations = @[@0.0, @(MAX(0.0, (width - 24.0) / width)), @1.0];
        }
        [CATransaction commit];
    }
}

static BOOL YTKACELayoutTopStack(UIView *overlay, NSDictionary<NSString *, UIStackView *> *stacks) {
    UIStackView *stack = stacks[YTKACEOverlayZoneTop];
    NSArray *spread = objc_getAssociatedObject(stack, YTKACETopSlotsAssociation);
    if (spread != nil) {
        YTKACESetStackFrame(stack, YTKACESpreadStackOverSlots(stack, spread[0], spread[1], spread[2]));
        objc_setAssociatedObject(stack, YTKACEOverlayPlacedAssociation,
                                 [NSValue valueWithCGSize:overlay.bounds.size], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return YES;
    }
    YTKACESpreadStackOverSlots(stack, nil, nil, nil);
    UIView *gear = YTKACEOverflowControl(overlay) ?:
        YTKACEFindSettingsControl(overlay, stacks[YTKACEOverlayZoneBelow]);
    if (gear == nil) return YTKACEZoneStackWasPlaced(stack, overlay);
    CGRect gearFrame = [gear convertRect:gear.bounds toView:overlay];
    CGFloat minX = CGRectGetMinX(gearFrame);
    YTKACEFindTopRowEdge(overlay, overlay, stacks.allValues, CGRectGetMidY(gearFrame), &minX);
    // YouTube's gap between icons; our buttons pad their icon by 8pt.
    YTKACEPlaceZoneStack(stack, overlay, minX - MAX(0.0, YTKACENativeTopGap(overlay, stacks.allValues) - 8.0),
                         CGRectGetMidY(gearFrame));
    return YES;
}

// The left column sits at the player's left edge (the right edge when the top row is
// mirrored), centered on the play button's row, between the title and the time.
static BOOL YTKACELayoutLeftStack(UIView *overlay, YTKACEColumnStackView *stack) {
    if (CGRectIsEmpty(overlay.bounds)) return NO;
    const CGRect safe = overlay.safeAreaLayoutGuide.layoutFrame;
    const CGFloat top = MAX(CGRectGetMinY(safe), 0.0) + 56.0;
    CGFloat bottom = MIN(CGRectGetMaxY(safe), CGRectGetHeight(overlay.bounds)) - 60.0;
    // Above the time and chapter row, which the fullscreen button sits on.
    UIView *fullscreen = YTKACEFullscreenAnchor(overlay.superview ?: overlay);
    if (fullscreen != nil) {
        const CGRect frame = [fullscreen convertRect:fullscreen.bounds toView:overlay];
        if (CGRectGetMinY(frame) > top + 40.0) bottom = MIN(bottom, CGRectGetMinY(frame) - 8.0);
    }
    // When YouTube mirrors its top row (right-to-left languages), the quality and other
    // below-row buttons sit under the gear on the left; the column moves to the right edge.
    // Same side rule as the row under the top buttons: the side found there, else the app's language.
    NSNumber *knownSide = objc_getAssociatedObject(overlay, YTKACEOverlayLeftSideAssociation);
    const BOOL rightSide = knownSide != nil ? knownSide.boolValue :
        UIApplication.sharedApplication.userInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    const CGFloat left = round(CGRectGetMinX(safe) + 12.0);
    const CGFloat right = round(MIN(CGRectGetMaxX(safe), CGRectGetWidth(overlay.bounds)) - 12.0);
    // YouTube's previous/next (or play) button: a wrapped column mustn't reach it.
    CGFloat limit = CGFLOAT_MAX;
    NSArray<NSString *> *neighbors = rightSide ? @[@"_nextButtonView", @"_playPauseButton"]
                                               : @[@"_previousButtonView", @"_playPauseButton"];
    for (NSString *name in neighbors) {
        Ivar ivar = class_getInstanceVariable(object_getClass(overlay), name.UTF8String);
        UIView *view = ivar != NULL ? object_getIvar(overlay, ivar) : nil;
        if (![view isKindOfClass:UIView.class] || view.hidden || view.alpha < 0.05 || view.window == nil) continue;
        CGRect frame = [view convertRect:view.bounds toView:overlay];
        limit = rightSide ? right - CGRectGetMaxX(frame) - 8.0 : CGRectGetMinX(frame) - 8.0 - left;
        break;
    }
    // Full size when it fits; otherwise smaller (to 70%) so it fits in fewer
    // columns, only as much as needed.
    const CGFloat room = MAX(40.0, bottom - top);
    CGFloat scale = 1.0;
    CGSize size = CGSizeZero;
    for (scale = 1.0; ; scale -= 0.05) {
        stack.maximumHeight = room / scale;
        size = [stack columnSize];
        if (size.width * scale <= limit || scale <= 0.7 + 0.001) break;
    }
    if (size.width <= 0.0) return NO;
    const CGSize shown = CGSizeMake(size.width * scale, size.height * scale);
    const CGFloat centerY = CGRectGetMidY(overlay.bounds);
    const CGFloat y = MIN(MAX(top, round(centerY - shown.height * 0.5)), MAX(top, bottom - shown.height));
    const CGAffineTransform transform = scale < 1.0 ? CGAffineTransformMakeScale(scale, scale) : CGAffineTransformIdentity;
    const CGRect bounds = CGRectMake(0.0, 0.0, ceil(size.width), ceil(size.height));
    const CGPoint center = CGPointMake(rightSide ? right - shown.width * 0.5 : left + shown.width * 0.5,
                                       y + shown.height * 0.5);
    if (!CGRectEqualToRect(stack.bounds, bounds) || !CGPointEqualToPoint(stack.center, center) ||
        !CGAffineTransformEqualToTransform(stack.transform, transform)) {
        [UIView performWithoutAnimation:^{
            stack.transform = transform;
            stack.bounds = bounds;
            stack.center = center;
        }];
    }
    return YES;
}

static BOOL YTKACELayoutBottomStack(UIView *overlay, NSDictionary<NSString *, UIStackView *> *stacks) {
    UIStackView *stack = stacks[YTKACEOverlayZoneBottom];
    UIView *fullscreen = YTKACEFullscreenAnchor(overlay.superview ?: overlay);
    if (fullscreen == nil) {
        // the bar may still be loading; look again shortly
        NSUInteger tries = [objc_getAssociatedObject(stack, YTKACEOverlayRetryAssociation) unsignedIntegerValue];
        if (tries < 6) {
            objc_setAssociatedObject(stack, YTKACEOverlayRetryAssociation, @(tries + 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            __weak UIView *weakOverlay = overlay;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [weakOverlay setNeedsLayout];
            });
        }
        return YTKACEZoneStackWasPlaced(stack, overlay);
    }
    objc_setAssociatedObject(stack, YTKACEOverlayRetryAssociation, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    CGRect frame = [fullscreen convertRect:fullscreen.bounds toView:overlay];
    if (!CGRectEqualToRect(frame, [objc_getAssociatedObject(stack, YTKACEOverlayAnchorAssociation) CGRectValue])) {
        objc_setAssociatedObject(stack, YTKACEOverlayAnchorAssociation, [NSValue valueWithCGRect:frame],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        YTKACEDebugLog(@"layout", @"bottom anchor %@ in %@ overlay=%@", NSStringFromCGRect(frame),
                       NSStringFromClass(fullscreen.superview.class), NSStringFromCGSize(overlay.bounds.size));
    }
    YTKACEPlaceZoneStack(stack, overlay, CGRectGetMinX(frame) - 4.0, CGRectGetMidY(frame));
    return YES;
}

// Fullscreen zone: right after the pill of buttons under the progress bar,
// on a frosted pill like YouTube's. Only while that bar is shown.
static UIView *YTKACEFindFullscreenActions(UIView *view, int depth) {
    if (depth > 10 || view.hidden) return nil;
    if ([NSStringFromClass(view.class) isEqualToString:@"YTFullscreenActionsView"]) return view;
    for (UIView *subview in view.subviews) {
        UIView *found = YTKACEFindFullscreenActions(subview, depth + 1);
        if (found != nil) return found;
    }
    return nil;
}

static void YTKACECollectGlass(UIView *view, NSMutableArray<UIView *> *found, int depth) {
    if (depth > 8 || view.hidden) return;
    if ([NSStringFromClass(view.class) isEqualToString:@"YTFrostedGlassView"] && CGRectGetWidth(view.bounds) > 1.0) {
        [found addObject:view];
    }
    for (UIView *subview in view.subviews) YTKACECollectGlass(subview, found, depth + 1);
}

extern NSArray<NSDictionary *> *YTKACEFullscreenGroups;
extern BOOL YTKACEFullscreenGroupFrame(NSString *group, UIView *view, CGRect *frame);

// Our buttons go in YouTube's pill: the bar code adds an empty node as wide
// as each of our groups, in the saved order among YouTube's buttons, and the
// row is laid over them with the gaps between groups matching.
static BOOL YTKACELayoutFullscreenStack(UIView *overlay, UIStackView *stack) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSMutableArray<NSNumber *> *widths = [NSMutableArray array];
    NSMutableArray<UIView *> *lastViews = [NSMutableArray array];
    YTKACEStackGroups(stack, names, widths, lastViews);
    NSMutableArray<NSDictionary *> *groups = [NSMutableArray array];
    for (NSUInteger index = 0; index < names.count; index++) {
        [groups addObject:@{@"id": names[index], @"width": @(widths[index].doubleValue + 8.0)}];
    }
    const BOOL wanted = groups.count != 0;
    // Nothing in this zone and no room left in YouTube's pill: skip the search.
    if (!wanted && YTKACEFullscreenGroups.count == 0) return NO;
    UIView *actions = YTKACEFindFullscreenActions(overlay.superview ?: overlay, 0);
    if (![groups isEqualToArray:YTKACEFullscreenGroups ?: @[]]) {
        YTKACEFullscreenGroups = wanted ? [groups copy] : nil;
        [actions setNeedsLayout];
        __weak UIView *weakOverlay = overlay;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakOverlay setNeedsLayout];
        });
    }
    if (!wanted || actions == nil || actions.window == nil || CGRectIsEmpty(actions.bounds)) return NO;
    // Outside fullscreen YouTube keeps the bar around, below the player.
    const CGRect bar = [actions convertRect:actions.bounds toView:overlay];
    if (CGRectGetMaxY(bar) > CGRectGetHeight(overlay.bounds) + 1.0 || CGRectGetMinY(bar) < 0.0 ||
        !CGRectIntersectsRect(bar, overlay.bounds)) return NO;
    NSMutableArray<NSValue *> *slots = [NSMutableArray array];
    for (NSString *name in names) {
        CGRect frame;
        if (!YTKACEFullscreenGroupFrame(name, actions, &frame)) break;
        [slots addObject:[NSValue valueWithCGRect:frame]];
    }
    // In YouTube's bar, above its glass, so it fades and hides with the bar.
    if (stack.superview != actions) [actions addSubview:stack];
    [actions bringSubviewToFront:stack];
    // The bar fades itself with the controls; the row just follows it.
    stack.alpha = 1.0;
    stack.userInteractionEnabled = YES;
    CGRect frame;
    if (slots.count == names.count) {
        frame = YTKACESpreadStackOverSlots(stack, slots, widths, lastViews);
        // The pill can finish its layout after ours; look again a few times.
        NSUInteger tries = [objc_getAssociatedObject(stack, YTKACEOverlayRetryAssociation) unsignedIntegerValue];
        if (CGRectEqualToRect(frame, stack.frame)) tries = 0;
        objc_setAssociatedObject(stack, YTKACEOverlayRetryAssociation, @(tries + 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (!CGRectEqualToRect(frame, stack.frame) && tries < 4) {
            __weak UIView *weakOverlay = overlay;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [weakOverlay setNeedsLayout];
            });
        }
    } else {
        // The empty nodes aren't laid out yet: the end of the pill.
        YTKACESpreadStackOverSlots(stack, nil, nil, nil);
        NSMutableArray<UIView *> *glass = [NSMutableArray array];
        YTKACECollectGlass(actions, glass, 0);
        UIView *pill = nil;
        for (UIView *view in glass) {
            if (pill == nil || CGRectGetMinX([view convertRect:view.bounds toView:actions]) <
                               CGRectGetMinX([pill convertRect:pill.bounds toView:actions])) pill = view;
        }
        if (pill == nil) return NO;
        const CGRect anchor = [pill convertRect:pill.bounds toView:actions];
        CGSize fitting = [stack systemLayoutSizeFittingSize:UILayoutFittingCompressedSize];
        frame = CGRectMake(round(CGRectGetMaxX(anchor) - 4.0 - fitting.width),
                           round(CGRectGetMidY(anchor) - 20.0), ceil(fitting.width), 40.0);
    }
    YTKACESetStackFrame(stack, frame);
    return YES;
}

// Features remember the last overlay that laid out, which can be another
// player's. Laying out the tapped button's overlay on touch down points them
// at the right player before the tap's action runs.
@interface YTKACEOverlayTapRouter : NSObject
+ (instancetype)sharedRouter;
- (void)buttonTouched:(UIButton *)button;
@end

@implementation YTKACEOverlayTapRouter

+ (instancetype)sharedRouter {
    static YTKACEOverlayTapRouter *router;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ router = [YTKACEOverlayTapRouter new]; });
    return router;
}

- (void)buttonTouched:(UIButton *)button {
    UIView *owner = objc_getAssociatedObject(button.superview, YTKACEOverlayOwnerAssociation);
    if (owner == nil) return;
    [owner setNeedsLayout];
    [owner layoutIfNeeded];
    // Like YouTube's own buttons: using one keeps the controls up.
    Class controllerClass = NSClassFromString(@"YTMainAppVideoPlayerOverlayViewController");
    SEL reset = NSSelectorFromString(@"resetAutoHideTimer");
    for (UIResponder *responder = owner; responder != nil; responder = responder.nextResponder) {
        if (controllerClass == Nil || ![responder isKindOfClass:controllerClass]) continue;
        if ([responder respondsToSelector:reset]) ((void (*)(id, SEL))objc_msgSend)(responder, reset);
        break;
    }
}

@end

// YouTube laid its fullscreen bar out again (rotation, a new video): our
// row there follows the pill's new spots.
static const void *YTKACESlotsSeenAssociation = &YTKACESlotsSeenAssociation;
static const void *YTKACEButtonSizeAssociation = &YTKACEButtonSizeAssociation;

void YTKACEFullscreenBarDidLayout(UIView *actions) {
    for (UIStackView *stack in YTKACEFullscreenStacks.allObjects) {
        if (stack.superview != actions || stack.hidden) continue;
        // Only when the pill's spots for our buttons moved.
        NSMutableArray *seen = [NSMutableArray array];
        for (NSDictionary *group in YTKACEFullscreenGroups) {
            CGRect frame;
            if (YTKACEFullscreenGroupFrame(group[@"id"], actions, &frame)) [seen addObject:[NSValue valueWithCGRect:frame]];
        }
        if ([seen isEqualToArray:objc_getAssociatedObject(stack, YTKACESlotsSeenAssociation) ?: @[]]) continue;
        objc_setAssociatedObject(stack, YTKACESlotsSeenAssociation, seen, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        __weak UIView *owner = objc_getAssociatedObject(stack, YTKACEOverlayOwnerAssociation);
        dispatch_async(dispatch_get_main_queue(), ^{ [owner setNeedsLayout]; });
    }
}

void YTKACEOverlayButtonResized(UIButton *button) {
    if (button == nil) return;
    const CGSize size = button.intrinsicContentSize;
    NSValue *old = objc_getAssociatedObject(button, YTKACEButtonSizeAssociation);
    if (old != nil && CGSizeEqualToSize(old.CGSizeValue, size)) return;
    objc_setAssociatedObject(button, YTKACEButtonSizeAssociation, [NSValue valueWithCGSize:size], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (old == nil) return;
    __weak UIView *owner = objc_getAssociatedObject(button.superview, YTKACEOverlayOwnerAssociation);
    dispatch_async(dispatch_get_main_queue(), ^{ [owner setNeedsLayout]; });
}

UIButton *YTKACEOverlayButton(UIStackView *stack,
                              NSString *identifier,
                              NSString *symbolName,
                              id target,
                              SEL action) {
    // the button may be in another zone's row after a layout change
    UIView *owner = objc_getAssociatedObject(stack, YTKACEOverlayOwnerAssociation) ?: stack.superview;
    NSDictionary<NSString *, UIStackView *> *stacks = owner != nil
        ? objc_getAssociatedObject(owner, YTKACEOverlayZoneStacksAssociation) : nil;
    for (UIStackView *row in stacks.allValues ?: @[stack]) {
        for (UIView *view in row.arrangedSubviews) {
            if (![view.accessibilityIdentifier isEqualToString:identifier] ||
                ![view isKindOfClass:UIButton.class]) continue;
            if (row != stack) {
                [row removeArrangedSubview:view];
                [view removeFromSuperview];
                [stack addArrangedSubview:view];
            }
            if (YTKACECurrentOverlayGroup != nil) {
                objc_setAssociatedObject(view, YTKACEOverlayGroupAssociation, YTKACECurrentOverlayGroup,
                                         OBJC_ASSOCIATION_COPY_NONATOMIC);
            }
            return (UIButton *)view;
        }
    }

    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.accessibilityIdentifier = identifier;
    button.accessibilityLabel = identifier;
    button.tintColor = UIColor.whiteColor;
    if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration *configuration =
            [UIImageSymbolConfiguration configurationWithPointSize:21.0
                                                            weight:UIImageSymbolWeightMedium];
        [button setPreferredSymbolConfiguration:configuration
                                forImageInState:UIControlStateNormal];
        [button setImage:[UIImage systemImageNamed:symbolName
                                  withConfiguration:configuration]
                forState:UIControlStateNormal];
    }
    button.imageView.contentMode = UIViewContentModeScaleAspectFit;
    [button addTarget:YTKACEOverlayTapRouter.sharedRouter action:@selector(buttonTouched:)
     forControlEvents:UIControlEventTouchDown];
    [button addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    [button.widthAnchor constraintEqualToConstant:40.0].active = YES;
    [button.heightAnchor constraintEqualToConstant:40.0].active = YES;
    if (YTKACECurrentOverlayGroup != nil) {
        objc_setAssociatedObject(button, YTKACEOverlayGroupAssociation, YTKACECurrentOverlayGroup,
                                 OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
    // A group's buttons keep the order they were made in (speed: - 1x +).
    static NSUInteger made;
    objc_setAssociatedObject(button, YTKACEOverlayMadeAssociation, @(++made), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [stack addArrangedSubview:button];
    return button;
}

void YTKACEDuoDeskControlsLayout(UIView *controls);

// Shrinking the video into the miniplayer resizes the player on every frame, with the controls
// hidden. Placing our buttons each time made that stutter: while they can't be seen, wait until
// the size settles. Showing the controls lays them out again anyway.
BOOL YTKACEOverlayLayoutCanWait(UIView *overlay) {
    static const void *sizeKey = &sizeKey;
    static const void *waitingKey = &waitingKey;
    NSValue *last = objc_getAssociatedObject(overlay, sizeKey);
    const CGSize size = overlay.bounds.size;
    const BOOL resized = last != nil && !CGSizeEqualToSize(last.CGSizeValue, size);
    if (last == nil || resized) {
        objc_setAssociatedObject(overlay, sizeKey, [NSValue valueWithCGSize:size], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (YTKACENativeControlsVisible || !resized) return NO;
    // Each new size starts the wait over, so only the last one lays out.
    NSUInteger turn = [objc_getAssociatedObject(overlay, waitingKey) unsignedIntegerValue] + 1;
    objc_setAssociatedObject(overlay, waitingKey, @(turn), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak UIView *weakOverlay = overlay;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIView *current = weakOverlay;
        if ([objc_getAssociatedObject(current, waitingKey) unsignedIntegerValue] == turn) [current setNeedsLayout];
    });
    return YES;
}

static void YTKACEControlsOverlayLayout(UIView *receiver, SEL selector) {
    if (OriginalControlsOverlayLayout != NULL) {
        ((void (*)(id, SEL))OriginalControlsOverlayLayout)(receiver, selector);
    }
    if (YTKACEOverlayLayoutCanWait(receiver)) return;

    NSDictionary<NSString *, UIStackView *> *stacks = YTKACEZoneStacks(receiver);
    UIStackView *stack = stacks[YTKACEOverlayZoneBelow];
    NSArray<NSDictionary *> *configurators = nil;
    @synchronized (YTKACEOverlayConfigurators) {
        configurators = [YTKACEOverlayConfigurators copy];
    }
    for (NSDictionary *entry in configurators) {
        YTKACEOverlayConfigurator configurator = entry[@"block"];
        NSString *identifier = entry[@"identifier"];
        YTKACECurrentOverlayGroup = identifier;
        configurator(receiver, stacks[YTKACEOverlayButtonZone(identifier)] ?: stack);
    }
    YTKACECurrentOverlayGroup = nil;
    for (NSString *zone in stacks) YTKACESortZoneStack(stacks[zone], zone);
    YTKACEOrderNativeTopRow(receiver, stacks.allValues, stacks[YTKACEOverlayZoneTop]);
    BOOL aligned = YTKACEAlignOverlayStack(receiver, stack);
    stack.hidden = !YTKACEStackHasVisibleButton(stack) || !aligned;

    UIStackView *top = stacks[YTKACEOverlayZoneTop];
    top.hidden = !YTKACEStackHasVisibleButton(top) || !YTKACELayoutTopStack(receiver, stacks);
    BOOL rowChanged = !top.hidden;
    for (UIView *item in YTKACEPinnedTopItems.allObjects) rowChanged = rowChanged || [item isDescendantOfView:receiver];
    YTKACEClipTitle(receiver, rowChanged);
    UIStackView *bottom = stacks[YTKACEOverlayZoneBottom];
    bottom.hidden = !YTKACEStackHasVisibleButton(bottom) || !YTKACELayoutBottomStack(receiver, stacks);
    YTKACEColumnStackView *leftColumn = (YTKACEColumnStackView *)stacks[YTKACEOverlayZoneLeft];
    leftColumn.hidden = !YTKACEStackHasVisibleButton((UIStackView *)leftColumn) || !YTKACELayoutLeftStack(receiver, leftColumn);
    UIStackView *fullscreen = stacks[YTKACEOverlayZoneFullscreen];
    // Always laid out: it also clears the room in YouTube's pill when empty.
    fullscreen.hidden = !YTKACELayoutFullscreenStack(receiver, fullscreen);
    stacks[YTKACEOverlayZoneMenu].hidden = YES;

    // Last, so the laptop-posture split moves the final positions.
    YTKACEDuoDeskControlsLayout(receiver);
}

void YTKACERegisterOverlayConfigurator(NSString *identifier,
                                       YTKACEOverlayConfigurator configurator) {
    if (identifier.length == 0 || configurator == nil) {
        return;
    }

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        YTKACEOverlayConfigurators = [NSMutableArray array];
    });

    @synchronized (YTKACEOverlayConfigurators) {
        for (NSDictionary *entry in YTKACEOverlayConfigurators) {
            if ([entry[@"identifier"] isEqualToString:identifier]) {
                return;
            }
        }
        [YTKACEOverlayConfigurators addObject:@{
            @"identifier": identifier,
            @"block": [configurator copy]
        }];
    }

    YTKACEInstallInstanceHook(@"YTMainAppControlsOverlayView",
                              @"layoutSubviews",
                              (IMP)YTKACEControlsOverlayLayout,
                              &OriginalControlsOverlayLayout);
    YTKACEInstallInstanceHook(@"YTMainAppControlsOverlayView",
                              @"setOverlayVisible:",
                              (IMP)YTKACEControlsSetOverlayVisible,
                              &OriginalControlsSetOverlayVisible);
    YTKACEInstallInstanceHook(@"YTMainAppControlsOverlayView",
                              @"setControlsOverlayVisible:",
                              (IMP)YTKACEControlsSetControlsVisible,
                              &OriginalControlsSetControlsVisible);
    YTKACEInstallInstanceHook(@"YTMainAppVideoPlayerOverlayView",
                              @"setOverlayVisible:",
                              (IMP)YTKACEVideoSetOverlayVisible,
                              &OriginalVideoSetOverlayVisible);
    YTKACEInstallInstanceHook(@"YTMainAppVideoPlayerOverlayView",
                              @"setControlsOverlayVisible:",
                              (IMP)YTKACEVideoSetControlsVisible,
                              &OriginalVideoSetControlsVisible);
    YTKACEInstallInstanceHook(@"YTMainAppControlsOverlayView",
                              @"setHidden:",
                              (IMP)YTKACEControlsSetHidden,
                              &OriginalControlsSetHidden);
}

static UIViewController *YTKACESheetPresenter(UIView *sourceView) {
    UIResponder *responder = sourceView;
    for (NSUInteger depth = 0; responder != nil && depth < 20; depth++) {
        SEL eventsSelector = NSSelectorFromString(@"eventsDelegate");
        if ([responder respondsToSelector:eventsSelector]) {
            id events = ((id (*)(id, SEL))objc_msgSend)(responder, eventsSelector);
            if (events != nil) return events;
        }
        if ([responder isKindOfClass:UIViewController.class]) {
            return (UIViewController *)responder;
        }
        responder = responder.nextResponder;
    }
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] ||
            scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isKeyWindow) window = candidate;
        }
    }
    UIViewController *top = window.rootViewController;
    while (top.presentedViewController != nil && !top.presentedViewController.isBeingDismissed) {
        top = top.presentedViewController;
    }
    return top;
}

static CFTimeInterval YTKACEOwnSheetShownAt;

BOOL YTKACEOwnSheetPresenting(void) {
    return YTKACEOwnSheetShownAt > 0.0 && CACurrentMediaTime() - YTKACEOwnSheetShownAt < 1.0;
}

id YTKACEMakeSheet(NSString *title, NSString *subtitle) {
    Class sheetClass = NSClassFromString(@"YTDefaultSheetController");
    if (sheetClass == Nil) return nil;
    SEL init = NSSelectorFromString(
        @"initWithSheetStyle:headerTitle:headerSubtitle:shouldDisableLogging:delegate:parentResponder:");
    id sheet = nil;
    if ([sheetClass instancesRespondToSelector:init]) {
        sheet = ((id (*)(id, SEL, NSInteger, id, id, BOOL, id, id))objc_msgSend)(
            [sheetClass alloc], init, 2, title, subtitle, NO, nil, nil);
    } else {
        SEL makeSheet = NSSelectorFromString(@"sheetControllerWithMessage:subMessage:delegate:parentResponder:");
        if (![sheetClass respondsToSelector:makeSheet]) return nil;
        sheet = ((id (*)(id, SEL, id, id, id, id))objc_msgSend)(sheetClass, makeSheet, title, subtitle, nil, nil);
    }
    return sheet;
}

BOOL YTKACEShowSheet(id sheet, UIViewController *presenter) {
    SEL present = NSSelectorFromString(@"presentFromViewController:animated:completion:");
    if (sheet == nil || presenter == nil || ![sheet respondsToSelector:present]) return NO;
    YTKACEOwnSheetShownAt = CACurrentMediaTime();
    ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(sheet, present, presenter, YES, nil);
    return YES;
}

// YouTube's sheet lays out each icon at its own size, so SF Symbols (all
// different widths and baselines) push the titles out of line. Draw each one
// centered in a 24pt square, the size of YouTube's own menu icons.
UIImage *YTKACESheetIcon(UIImage *icon) {
    if (![icon isKindOfClass:UIImage.class] || icon.size.width <= 0.0 || icon.size.height <= 0.0) return icon;
    const CGFloat side = 24.0;
    if (fabs(icon.size.width - side) < 0.5 && fabs(icon.size.height - side) < 0.5) return icon;
    CGFloat scale = MIN(1.0, MIN(side / icon.size.width, side / icon.size.height));
    CGSize size = CGSizeMake(icon.size.width * scale, icon.size.height * scale);
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side) format:format];
    UIImage *drawn = [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *context) {
        [icon drawInRect:CGRectMake((side - size.width) / 2.0, (side - size.height) / 2.0,
                                    size.width, size.height)];
    }];
    return icon.renderingMode == UIImageRenderingModeAlwaysOriginal
        ? drawn : [drawn imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

void YTKACEPresentNativeSheet(NSString *title,
                              NSString *subtitle,
                              UIView *sourceView,
                              NSArray<NSDictionary *> *actions) {
    Class actionClass = NSClassFromString(@"YTActionSheetAction");
    SEL makeSimple = NSSelectorFromString(@"actionWithTitle:iconImage:style:handler:");
    SEL makeDetailed = NSSelectorFromString(
        @"actionWithTitle:iconImage:secondaryIconImage:accessibilityIdentifier:handler:");
    SEL makeValued = NSSelectorFromString(
        @"actionWithTitle:currentValue:iconImage:accessibilityIdentifier:handler:");
    SEL makeSelectable = NSSelectorFromString(
        @"actionWithTitle:subtitle:iconImage:visiblySelected:accessibilityLabel:"
        @"accessibilityIdentifier:handler:");
    SEL makeSubtitled = NSSelectorFromString(
        @"actionWithTitle:subtitle:iconImage:accessibilityIdentifier:handler:");
    SEL addAction = NSSelectorFromString(@"addAction:");
    if (actionClass == Nil ||
        ![actionClass respondsToSelector:makeSimple]) {
        return;
    }
    id sheet = YTKACEMakeSheet(title.length != 0 ? title : nil, subtitle.length != 0 ? subtitle : nil);
    if (sheet == nil || ![sheet respondsToSelector:addAction]) return;

    for (NSDictionary *original in actions) {
        NSMutableDictionary *item = [original mutableCopy];
        if (item[@"icon"] != nil) item[@"icon"] = YTKACESheetIcon(item[@"icon"]);
        dispatch_block_t handler = item[@"handler"];
        UIImage *secondary = item[@"secondary"];
        NSString *value = item[@"value"];
        NSString *subtitle = item[@"subtitle"];
        id action = nil;
        BOOL checked = [item[@"check"] boolValue];
        if ((checked || value.length != 0) && [actionClass respondsToSelector:makeValued]) {
            action = ((id (*)(id, SEL, id, id, id, id, id))objc_msgSend)(
                actionClass, makeValued, item[@"title"], value ?: @"", item[@"icon"], nil, handler);
            UIImage *mark = checked ? (secondary ?: [[UIImage systemImageNamed:@"checkmark"]
                imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]) : secondary;
            SEL setSecondary = NSSelectorFromString(@"setSecondaryIconImage:");
            if (mark != nil && [action respondsToSelector:setSecondary]) {
                ((void (*)(id, SEL, id))objc_msgSend)(action, setSecondary, mark);
            }
        } else if ((subtitle.length != 0 || item[@"selected"] != nil) &&
                   [actionClass respondsToSelector:makeSelectable]) {
            // Rows without a subtitle use the simple row below: this one
            // places the icon for two lines, so a single line sits too high.
            action = ((id (*)(id, SEL, id, id, id, BOOL, id, id, id))objc_msgSend)(
                actionClass, makeSelectable, item[@"title"], subtitle,
                item[@"icon"], [item[@"selected"] boolValue], nil, nil, handler);
        } else if (subtitle.length != 0 &&
                   [actionClass respondsToSelector:makeSubtitled]) {
            action = ((id (*)(id, SEL, id, id, id, id, id))objc_msgSend)(
                actionClass, makeSubtitled, item[@"title"], subtitle,
                item[@"icon"], nil, handler);
        } else if (value.length != 0 && [actionClass respondsToSelector:makeValued]) {
            action = ((id (*)(id, SEL, id, id, id, id, id))objc_msgSend)(
                actionClass, makeValued, item[@"title"], value, item[@"icon"],
                nil, handler);
            SEL setSecondary = NSSelectorFromString(@"setSecondaryIconImage:");
            if (secondary != nil && [action respondsToSelector:setSecondary]) {
                ((void (*)(id, SEL, id))objc_msgSend)(
                    action, setSecondary, secondary);
            }
        } else if (secondary != nil && [actionClass respondsToSelector:makeDetailed]) {
            action = ((id (*)(id, SEL, id, id, id, id, id))objc_msgSend)(
                actionClass, makeDetailed, item[@"title"], item[@"icon"],
                secondary, nil, handler);
        } else {
            action = ((id (*)(id, SEL, id, id, NSInteger, id))objc_msgSend)(
                actionClass, makeSimple, item[@"title"], item[@"icon"], 0, handler);
        }
        if (action != nil) {
            ((void (*)(id, SEL, id))objc_msgSend)(sheet, addAction, action);
        }
    }

    YTKACEShowSheet(sheet, YTKACESheetPresenter(sourceView));
}

#pragma mark - Buttons in the fullscreen ⋯ menu

#import "../Runtime/Localization.h"

static IMP OriginalSheetPresentFromView;
static IMP OriginalSheetPresentFromViewScrim;
static IMP OriginalSheetPresentFromController;

static BOOL YTKACEInFullscreenBar(UIView *view) {
    for (UIView *current = view; current != nil; current = current.superview) {
        if ([NSStringFromClass(current.class) isEqualToString:@"YTFullscreenActionsView"]) return YES;
    }
    return NO;
}

// The made button for one of ours in the ⋯ zone. A group (speed's - 1x +)
// is reached through its titled button, which opens its menu.
static UIButton *YTKACEMenuButtonFor(NSString *identifier) {
    NSMutableArray<UIButton *> *group = [NSMutableArray array];
    for (UIButton *button in YTKACEOverlayMenuButtons()) {
        NSString *owner = objc_getAssociatedObject(button, YTKACEOverlayGroupAssociation);
        if ([button.accessibilityIdentifier isEqualToString:identifier] || [owner isEqualToString:identifier]) {
            [group addObject:button];
        }
    }
    for (UIButton *button in group) {
        if ([button titleForState:UIControlStateNormal].length != 0) return button;
    }
    return group.firstObject;
}

// Adds a row per YTKACE button the user put in ⋯ to the sheet YouTube opens
// from the fullscreen bar's ⋯.
static char YTKACEMenuRowsAddedKey;
static NSMutableSet<NSString *> *YTKACEMenuRowTitles;
static IMP OriginalDialogActionLayout;

// Our rows are native sheet rows; YouTube's are drawn by its Elements code
// with semibold white text closer to the icon. Match them.
static void YTKACEDialogActionLayout(UIButton *receiver, SEL selector) {
    // Changing the label below can lay the row out again; don't recurse.
    static BOOL laying;
    ((void (*)(id, SEL))OriginalDialogActionLayout)(receiver, selector);
    if (laying) return;
    UILabel *label = receiver.titleLabel;
    if (label.text.length == 0 || ![YTKACEMenuRowTitles containsObject:label.text]) return;
    // The first pass runs before the row has a size; wait for a real one.
    if (CGRectGetWidth(receiver.bounds) < 1.0) return;
    laying = YES;
    label.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightSemibold];
    label.textColor = UIColor.labelColor;
    UIImageView *icon = receiver.imageView;
    if (icon.image != nil) {
        CGRect frame = label.frame;
        CGRect iconFrame = icon.frame;
        // Go by where the icon actually is, not the reported layout direction.
        const BOOL iconOnRight = CGRectGetMidX(icon.frame) > CGRectGetWidth(receiver.bounds) / 2.0;
        if (iconOnRight) {
            // Right-to-left: the icon is on the right, the text to its left.
            const CGFloat right = CGRectGetMaxX(icon.frame) - 36.0;
            frame.origin.x = MIN(CGRectGetMinX(frame), 16.0);
            frame.size.width = MAX(0.0, right - CGRectGetMinX(frame));
            label.frame = frame;
            if (label.textAlignment != NSTextAlignmentRight) label.textAlignment = NSTextAlignmentRight;
            iconFrame.origin.x = CGRectGetMaxX(icon.frame) - 22.0 + (22.0 - CGRectGetWidth(iconFrame)) / 2.0;
        } else {
            const CGFloat x = CGRectGetMinX(icon.frame) + 36.0;
            frame.size.width += CGRectGetMinX(frame) - x;
            frame.origin.x = x;
            label.frame = frame;
            if (label.textAlignment != NSTextAlignmentLeft) label.textAlignment = NSTextAlignmentLeft;
            iconFrame.origin.x = CGRectGetMinX(icon.frame) + (22.0 - CGRectGetWidth(iconFrame)) / 2.0;
        }
        icon.frame = iconFrame;
        icon.tintColor = UIColor.labelColor;
    }
    laying = NO;
}

extern BOOL YTKACEIsFullscreenOverflowSource(UIView *view);

static void YTKACEAddMenuRows(id sheet, UIView *source) {
    if (!YTKACEMasterEnabled() || !YTKACEInFullscreenBar(source)) return;
    // Only ⋯'s menu: Save opens a sheet from the same bar, and it got our rows too (and looked like ⋯).
    if (!YTKACEIsFullscreenOverflowSource(source)) {
        YTKACEDebugLog(@"menurows", @"skipped a sheet from %@ (not ⋯)", NSStringFromClass(source.class));
        return;
    }
    if (objc_getAssociatedObject(sheet, &YTKACEMenuRowsAddedKey) != nil) return;
    objc_setAssociatedObject(sheet, &YTKACEMenuRowsAddedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    Class actionClass = NSClassFromString(@"YTActionSheetAction");
    SEL make = NSSelectorFromString(@"actionWithTitle:iconImage:style:handler:");
    SEL add = NSSelectorFromString(@"addAction:");
    SEL style = NSSelectorFromString(@"maybeApplyBuenosAiresStyleToAction:");
    if (actionClass == Nil || ![actionClass respondsToSelector:make] || ![sheet respondsToSelector:add]) return;
    for (NSString *identifier in YTKACEOverlayZoneOrder(YTKACEOverlayZoneMenu)) {
        if (!YTKACEOverlayButtonEnabled(identifier) || YTKACEMenuButtonFor(identifier) == nil) continue;
        NSDictionary *entry = nil;
        for (NSDictionary *candidate in YTKACEOverlayButtonCatalog()) {
            if ([candidate[@"id"] isEqualToString:identifier]) entry = candidate;
        }
        if (entry == nil) continue;
        // The image the player button uses, so the row looks like the button.
        UIImage *icon = [YTKACEMenuButtonFor(identifier) imageForState:UIControlStateNormal] ?:
            [UIImage systemImageNamed:entry[@"symbol"]];
        icon = [icon imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        void (^handler)(id) = ^(__unused id action) {
            // After YouTube's sheet is gone, so ours can show.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [YTKACEMenuButtonFor(identifier) sendActionsForControlEvents:UIControlEventTouchUpInside];
            });
        };
        NSString *title = YTKACEOverlayButtonName(identifier, YTKACELocalized(entry[@"title"]));
        // Buttons that show a value (quality, speed) keep it in the row.
        NSString *value = [YTKACEMenuButtonFor(identifier).currentTitle
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        // On/off buttons (loop) show their state instead.
        if (value.length == 0) {
            value = YTKACEMenuButtonFor(identifier).accessibilityValue;
            // A renamed "On" (button editor, second field for loop).
            if ([value isEqualToString:YTKACELocalized(@"On")]) {
                value = YTKACEOverlayButtonName([identifier stringByAppendingString:@".on"], value);
            }
        }
        if (value.length != 0 && ![value isEqualToString:title]) {
            title = [NSString stringWithFormat:@"%@ · %@", title, value];
        }
        if (YTKACEMenuRowTitles == nil) {
            YTKACEMenuRowTitles = [NSMutableSet set];
            YTKACEInstallInstanceHook(@"GOODialogActionMDCButton", @"layoutSubviews",
                                      (IMP)YTKACEDialogActionLayout, &OriginalDialogActionLayout);
        }
        [YTKACEMenuRowTitles addObject:title];
        id action = ((id (*)(id, SEL, id, id, NSInteger, id))objc_msgSend)(
            actionClass, make, title, icon, 0, handler);
        if (action == nil) continue;
        if ([sheet respondsToSelector:style]) ((void (*)(id, SEL, id))objc_msgSend)(sheet, style, action);
        ((void (*)(id, SEL, id))objc_msgSend)(sheet, add, action);
    }
}

static void YTKACESheetPresentFromView(id receiver, SEL selector, UIView *view, BOOL animated, id completion) {
    YTKACEAddMenuRows(receiver, view);
    ((void (*)(id, SEL, id, BOOL, id))OriginalSheetPresentFromView)(receiver, selector, view, animated, completion);
}

static void YTKACESheetPresentFromViewScrim(id receiver, SEL selector, UIView *view, BOOL animated, id completion,
                                            id scrim) {
    YTKACEAddMenuRows(receiver, view);
    ((void (*)(id, SEL, id, BOOL, id, id))OriginalSheetPresentFromViewScrim)(receiver, selector, view, animated,
                                                                              completion, scrim);
}

static void YTKACESheetPresentFromController(id receiver, SEL selector, id controller, BOOL animated, id completion) {
    SEL source = NSSelectorFromString(@"sourceView");
    UIView *view = [receiver respondsToSelector:source] ? ((id (*)(id, SEL))objc_msgSend)(receiver, source) : nil;
    YTKACEAddMenuRows(receiver, view);
    ((void (*)(id, SEL, id, BOOL, id))OriginalSheetPresentFromController)(receiver, selector, controller, animated,
                                                                           completion);
}

__attribute__((constructor)) static void YTKACEInstallMenuRowHooks(void) {
    YTKACEInstallInstanceHook(@"YTDefaultSheetController", @"presentFromView:animated:completion:",
                              (IMP)YTKACESheetPresentFromView, &OriginalSheetPresentFromView);
    YTKACEInstallInstanceHook(@"YTDefaultSheetController", @"presentFromView:animated:completion:scrimColor:",
                              (IMP)YTKACESheetPresentFromViewScrim, &OriginalSheetPresentFromViewScrim);
    YTKACEInstallInstanceHook(@"YTDefaultSheetController", @"presentFromViewController:animated:completion:",
                              (IMP)YTKACESheetPresentFromController, &OriginalSheetPresentFromController);
}
