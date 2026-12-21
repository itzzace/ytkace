// An app's own tab bar mirrored into the iPhone Duo's system vertical tab bar,
// and optionally into the system's floating bottom tab bar where the Duo shows
// no vertical bar (unfolded portrait).
//
// iOS 27.1 draws a UITabBarController's tabs in the Duo's vertical bar: a glass
// column beside the status items that expands with labels when held or dragged.
// Apps that draw their own tab bar (Plex 8.45's standalone UITabBar, YouTube's
// floating pivot bar) get none of that. DUOMirroredTabBar hosts a real
// UITabBarController with the same tabs on the window's root view controller.
// Its pages are empty and transparent and its view passes touches through
// except on the system's tab buttons, so only the system's tab bar is visible
// and touchable. Choosing a tab calls the app's handler, which presses the
// app's own tab, so the app's navigation runs unchanged.
//
// Patterns from Plex Reborn (PlexDuoTabBar.m) and YTKACE (DuoTabBar.mm); see
// docs/duo-playbook/tab-bar-on-vertical-bar.md.
#import "DuoKit.h"
#import <objc/message.h>
#import <objc/runtime.h>

static const CGFloat DUOTabIconSide = 24;

@implementation DUOMirroredTab

+ (instancetype)tabWithTitle:(NSString *)title image:(UIImage *)image selectedImage:(UIImage *)selectedImage {
    DUOMirroredTab *tab = [self new];
    tab.title = title ?: @"";
    tab.image = image;
    tab.selectedImage = selectedImage;
    return tab;
}

@end

#pragma mark - Icons

// The system tints tab images; apps draw theirs in their own colors and at
// slightly different sizes, and the vertical bar draws them at natural size.
// Redraw each once as a template in the same square, cached on the source.
static UIImage *DUOSquareTemplate(UIImage *image) {
    if (image == nil) return nil;
    static const void *cacheKey = &cacheKey;
    UIImage *cached = objc_getAssociatedObject(image, cacheKey);
    if (cached) return cached;
    CGSize box = CGSizeMake(DUOTabIconSide, DUOTabIconSide);
    CGFloat scale = MIN(box.width / MAX(image.size.width, 1), box.height / MAX(image.size.height, 1));
    CGSize drawn = CGSizeMake(image.size.width * scale, image.size.height * scale);
    // A photo (the profile picture on the You tab) is neither a template nor
    // a symbol: keep its colors, clipped to a circle, instead of tinting it
    // into a solid shape.
    BOOL photo = image.renderingMode != UIImageRenderingModeAlwaysTemplate && !image.isSymbolImage;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:box];
    UIImage *result = [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *context) {
        CGRect frame = CGRectMake((box.width - drawn.width) / 2, (box.height - drawn.height) / 2,
                                  drawn.width, drawn.height);
        if (photo) [[UIBezierPath bezierPathWithOvalInRect:frame] addClip];
        [image drawInRect:frame];
    }];
    result = [result imageWithRenderingMode:photo ? UIImageRenderingModeAlwaysOriginal
                                                  : UIImageRenderingModeAlwaysTemplate];
    objc_setAssociatedObject(image, cacheKey, result, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return result;
}

#pragma mark - Pass-through host view

// The tab bar controller covers the whole screen; touches anywhere except its
// tab buttons must reach the app underneath. The full-screen floating bar
// container around the tabs must pass touches through too, or it swallows taps
// on other vertical bar buttons.
static UIView *DUOPassThroughHitTest(UIView *self, SEL _cmd, CGPoint point, UIEvent *event) {
    struct objc_super parent = { self, class_getSuperclass(object_getClass(self)) };
    UIView *hit = ((UIView *(*)(struct objc_super *, SEL, CGPoint, UIEvent *))objc_msgSendSuper)(
        &parent, _cmd, point, event);
    for (UIView *view = hit; view != nil && view != self; view = view.superview) {
        NSString *name = NSStringFromClass(view.class);
        if ([name containsString:@"FloatingBarContainer"] || [name containsString:@"FloatingBarHosting"]) return nil;
        if ([name containsString:@"TabButton"] || [name containsString:@"TabBarItemPlatter"] ||
            [name containsString:@"TabBarExpansion"] || [view isKindOfClass:UITabBar.class]) {
            return hit;
        }
    }
    return nil;
}

static void DUOMakePassThrough(UIView *view) {
    NSString *name = [@"DUOPassThrough_" stringByAppendingString:NSStringFromClass(view.class)];
    Class subclass = NSClassFromString(name);
    if (subclass == Nil) {
        subclass = objc_allocateClassPair(view.class, name.UTF8String, 0);
        Method method = class_getInstanceMethod(UIView.class, @selector(hitTest:withEvent:));
        class_addMethod(subclass, @selector(hitTest:withEvent:), (IMP)DUOPassThroughHitTest,
                        method_getTypeEncoding(method));
        objc_registerClassPair(subclass);
    }
    object_setClass(view, subclass);
}

// The system places the vertical tab bar inside its host's safe area. On the
// unfolded screen the window does not reserve the bar's column (it reports a
// top inset instead), so the tabs would sit flush against the screen edge.
static void DUOReserveColumn(UIViewController *host, UIWindow *window, NSInteger edge) {
    UIEdgeInsets windowSafe = window.safeAreaInsets;
    UIEdgeInsets extra = UIEdgeInsetsZero;
    if (edge == 2) extra.right = MAX(0, DUOVerticalBarColumnWidth - windowSafe.right);
    if (edge == 1) extra.left = MAX(0, DUOVerticalBarColumnWidth - windowSafe.left);
    if (!UIEdgeInsetsEqualToEdgeInsets(host.additionalSafeAreaInsets, extra)) host.additionalSafeAreaInsets = extra;
}

#pragma mark - Overflow menu

// The tabs that don't fit, in a small list that opens from the "…" button.
@interface DUOOverflowMenu : UITableViewController
- (instancetype)initWithPages:(NSArray<UIViewController *> *)pages indexes:(NSArray<NSNumber *> *)indexes
                    tintColor:(UIColor *)tintColor handler:(void (^)(NSUInteger index))handler;
@end

@implementation DUOOverflowMenu {
    NSArray<UIViewController *> *_pages;
    NSArray<NSNumber *> *_indexes;
    void (^_handler)(NSUInteger);
}

- (instancetype)initWithPages:(NSArray<UIViewController *> *)pages indexes:(NSArray<NSNumber *> *)indexes
                    tintColor:(UIColor *)tintColor handler:(void (^)(NSUInteger))handler {
    if ((self = [super initWithStyle:UITableViewStylePlain])) {
        _pages = pages;
        _indexes = indexes;
        _handler = [handler copy];
        self.view.tintColor = tintColor;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.backgroundColor = UIColor.clearColor;
    self.tableView.rowHeight = 48;
    self.tableView.scrollEnabled = NO;
    self.tableView.separatorInset = UIEdgeInsetsMake(0, 52, 0, 0);
    self.tableView.tableFooterView = [UIView new];
    self.preferredContentSize = CGSizeMake(220, 48 * _indexes.count - 1);
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)_indexes.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"tab"] ?:
        [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"tab"];
    UITabBarItem *item = _pages[_indexes[(NSUInteger)indexPath.row].unsignedIntegerValue].tabBarItem;
    cell.backgroundColor = UIColor.clearColor;
    cell.textLabel.text = item.title;
    cell.imageView.image = item.image;
    cell.imageView.tintColor = UIColor.labelColor;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    NSUInteger index = _indexes[(NSUInteger)indexPath.row].unsignedIntegerValue;
    void (^handler)(NSUInteger) = _handler;
    [self dismissViewControllerAnimated:YES completion:^{
        if (handler) handler(index);
    }];
}

@end

#pragma mark - Mirrored tab bar

@interface DUOMirroredTabBar () <UITabBarControllerDelegate, UIPopoverPresentationControllerDelegate>
@property (nonatomic, strong) UITabBarController *controller;
@property (nonatomic, copy) void (^selectHandler)(NSUInteger index);
@property (nonatomic, copy) NSArray<NSString *> *titles;
@property (nonatomic) BOOL rebuildScheduled;
@property (nonatomic) NSUInteger rebuilds;
@end

@implementation DUOMirroredTabBar

- (instancetype)initWithSelectHandler:(void (^)(NSUInteger))selectHandler {
    if ((self = [super init])) {
        _selectHandler = [selectHandler copy];
        _controller = [UITabBarController new];
        _controller.delegate = self;
        self.tintColor = UIColor.labelColor;
    }
    return self;
}

- (void)setTintColor:(UIColor *)tintColor {
    _tintColor = tintColor;
    // The vertical bar draws the tabs in the controller's view, outside its
    // tabBar, so the view needs the tint too.
    self.controller.tabBar.tintColor = tintColor;
    self.controller.view.tintColor = tintColor;
}

- (BOOL)showing {
    return self.controller.parentViewController != nil && !self.controller.view.hidden;
}

- (UIView *)hostView {
    return self.controller.viewIfLoaded;
}

- (BOOL)showTabs:(NSArray<DUOMirroredTab *> *)tabs selectedIndex:(NSUInteger)selectedIndex inWindow:(UIWindow *)window {
    NSInteger edge = DUOVerticalBarEdge(window);
    UIViewController *root = window.rootViewController;
    if ((edge == 0 && !self.showsBottomBar) || root == nil || tabs.count == 0) {
        [self hide];
        return NO;
    }
    UITabBarController *controller = self.controller;
    if (controller.parentViewController != root) {
        [controller willMoveToParentViewController:nil];
        [controller.view removeFromSuperview];
        [controller removeFromParentViewController];
        [root addChildViewController:controller];
        controller.view.backgroundColor = UIColor.clearColor;
        DUOMakePassThrough(controller.view);
        [root.view addSubview:controller.view];
        [controller didMoveToParentViewController:root];
    }

    NSArray<NSString *> *titles = [tabs valueForKey:@"title"];
    if (![titles isEqualToArray:self.titles]) {
        self.titles = titles;
        NSMutableArray *pages = [NSMutableArray array];
        for (__unused NSString *title in titles) {
            UIViewController *page = [UIViewController new];
            page.view.backgroundColor = UIColor.clearColor;
            page.view.userInteractionEnabled = NO;
            [pages addObject:page];
        }
        controller.viewControllers = pages;
    }
    NSArray<UIViewController *> *pages = controller.viewControllers;
    for (NSUInteger index = 0; index < pages.count && index < tabs.count; index++) {
        DUOMirroredTab *tab = tabs[index];
        UITabBarItem *item = pages[index].tabBarItem;
        UIImage *image = DUOSquareTemplate(tab.image ?: tab.selectedImage);
        UIImage *selected = DUOSquareTemplate(tab.selectedImage ?: tab.image);
        if (![item.title isEqualToString:tab.title]) item.title = tab.title;
        if (item.image != image) item.image = image;
        if (item.selectedImage != selected) item.selectedImage = selected;
        item.accessibilityLabel = tab.accessibilityLabel ?: tab.title;
    }
    // On a narrow screen (the outer display, unfolded landscape) the system keeps four tabs and puts
    // the rest under "More", a list that sits inside this pass-through view and can't be touched.
    // That list is never shown: "More" opens a menu of the remaining tabs instead, and stays
    // selected while one of them is.
    UINavigationController *more = controller.moreNavigationController;
    more.view.hidden = YES;
    if (selectedIndex < pages.count) {
        if ([self isOverflowIndex:selectedIndex]) {
            if (controller.selectedViewController != more) controller.selectedViewController = more;
        } else if (controller.selectedIndex != selectedIndex) {
            controller.selectedIndex = selectedIndex;
        }
    }

    controller.view.hidden = NO;
    DUOReserveColumn(controller, window, edge);
    if (!CGRectEqualToRect(controller.view.frame, root.view.bounds)) controller.view.frame = root.view.bounds;
    if (root.view.subviews.lastObject != controller.view) [root.view bringSubviewToFront:controller.view];
    if (edge != 0) [self rebuildIfNoVerticalBar];
    return YES;
}

// Launched straight into a pose with the vertical bar (unfolded landscape),
// the system leaves the tabs in a zero-height bottom bar until the screen size
// changes (a rotation fixes it). Flipping the size class once does the same.
- (void)rebuildIfNoVerticalBar {
    if (self.rebuildScheduled) return;
    self.rebuildScheduled = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.rebuildScheduled = NO;
        UITabBarController *controller = self.controller;
        UIViewController *root = controller.parentViewController;
        if (root == nil || controller.view.hidden || DUOVerticalBarEdge(controller.view.window) == 0) return;
        for (UIView *outer in controller.view.subviews) {
            for (UIView *view in outer.subviews) {
                if ([NSStringFromClass(view.class) containsString:@"FloatingBarContainer"]) return;
            }
        }
        if (self.rebuilds >= 3) return;
        self.rebuilds++;
        // A size class change makes the system choose the tab bar's place
        // again, the way a rotation does.
        // Called by name: the CI SDK predates traitOverrides (iOS 17).
        SEL overridesSel = NSSelectorFromString(@"traitOverrides");
        Class sizeTrait = NSClassFromString(@"UITraitHorizontalSizeClass");
        if ([controller respondsToSelector:overridesSel] && sizeTrait != Nil) {
            id overrides = ((id (*)(id, SEL))objc_msgSend)(controller, overridesSel);
            ((void (*)(id, SEL, NSInteger))objc_msgSend)(overrides, NSSelectorFromString(@"setHorizontalSizeClass:"),
                                                       UIUserInterfaceSizeClassCompact);
            [controller.view layoutIfNeeded];
            dispatch_async(dispatch_get_main_queue(), ^{
                ((void (*)(id, SEL, Class))objc_msgSend)(overrides, NSSelectorFromString(@"removeTrait:"), sizeTrait);
                [controller.view setNeedsLayout];
                [self rebuildIfNoVerticalBar];
            });
        }
        NSLog(@"[DuoKit] rebuilt tab bar for the vertical bar (%lu)", (unsigned long)self.rebuilds);
    });
}

- (void)hide {
    if (self.controller.isViewLoaded) self.controller.view.hidden = YES;
}

// Tabs the system moved under "More": those without a button of their own.
- (BOOL)isOverflowIndex:(NSUInteger)index {
    NSArray<UIViewController *> *pages = self.controller.viewControllers;
    if (index >= pages.count) return NO;
    NSArray<UITabBarItem *> *shown = self.controller.tabBar.items;
    return shown.count > 0 && ![shown containsObject:pages[index].tabBarItem];
}

// The "…" button in the system bar: the last tab button (lowest in the vertical bar, rightmost in
// the bottom bar).
- (UIView *)moreButtonIn:(UIView *)view {
    UIView *best = nil;
    CGFloat bestScore = -CGFLOAT_MAX;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:view];
    while (queue.count > 0) {
        UIView *current = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if (current.hidden || current.alpha < 0.01) continue;
        NSString *name = NSStringFromClass(current.class);
        if ([name containsString:@"TabButton"] && current.window != nil) {
            CGRect frame = [current convertRect:current.bounds toView:nil];
            CGFloat score = CGRectGetMidX(frame) + CGRectGetMidY(frame);
            if (score > bestScore) { bestScore = score; best = current; }
            continue;
        }
        [queue addObjectsFromArray:current.subviews];
    }
    return best;
}

- (void)showOverflowMenu {
    UITabBarController *controller = self.controller;
    UIViewController *root = controller.parentViewController;
    if (root == nil || root.presentedViewController != nil) return;
    NSMutableArray<NSNumber *> *indexes = [NSMutableArray array];
    NSArray<UIViewController *> *pages = controller.viewControllers;
    for (NSUInteger index = 0; index < pages.count; index++) {
        if ([self isOverflowIndex:index]) [indexes addObject:@(index)];
    }
    if (indexes.count == 0) return;
    __weak typeof(self) weakSelf = self;
    DUOOverflowMenu *menu = [[DUOOverflowMenu alloc] initWithPages:pages indexes:indexes
                                                          tintColor:self.tintColor
                                                            handler:^(NSUInteger index) {
        if (weakSelf.selectHandler) weakSelf.selectHandler(index);
    }];
    menu.modalPresentationStyle = UIModalPresentationPopover;
    UIPopoverPresentationController *popover = menu.popoverPresentationController;
    popover.delegate = self;
    UIView *anchor = [self moreButtonIn:controller.view];
    if (anchor != nil) {
        popover.sourceView = anchor;
        popover.sourceRect = anchor.bounds;
    } else {
        popover.sourceView = root.view;
        popover.sourceRect = CGRectMake(CGRectGetMaxX(root.view.bounds) - 40, CGRectGetMaxY(root.view.bounds) - 40, 1, 1);
    }
    [root presentViewController:menu animated:YES completion:nil];
}

// Keep it a popover on iPhone instead of a full-screen sheet.
- (UIModalPresentationStyle)adaptivePresentationStyleForPresentationController:(UIPresentationController *)controller
                                                               traitCollection:(UITraitCollection *)traitCollection {
    return UIModalPresentationNone;
}

- (BOOL)tabBarController:(UITabBarController *)tabBarController
    shouldSelectViewController:(UIViewController *)viewController {
    if (viewController == tabBarController.moreNavigationController) {
        [self showOverflowMenu];
        return NO;
    }
    return YES;
}

- (void)tabBarController:(UITabBarController *)tabBarController
    didSelectViewController:(UIViewController *)viewController {
    NSUInteger index = [tabBarController.viewControllers indexOfObject:viewController];
    if (index != NSNotFound && self.selectHandler) self.selectHandler(index);
}

@end

#pragma mark - Covering the app's own bar

static NSString *const DUOCoverMaskName = @"DUOMirroredTabBarCover";

void DUOSetViewCovered(UIView *view, BOOL covered) {
    BOOL current = [view.layer.mask.name isEqualToString:DUOCoverMaskName];
    if (covered == current) return;
    if (covered) {
        CALayer *mask = [CALayer layer];
        mask.name = DUOCoverMaskName;
        view.layer.mask = mask;
        view.userInteractionEnabled = NO;
    } else {
        view.layer.mask = nil;
        view.userInteractionEnabled = YES;
    }
}
