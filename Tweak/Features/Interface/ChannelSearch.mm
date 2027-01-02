// A search button in a channel page's row of tabs that searches that channel.
// The results open as a normal YouTube page, with the search in its top bar.
// YouTube's iPhone service ignores the search and sends the channel's Home, so
// these requests go out as YouTube's mobile site, signed out, and the response
// is turned into the app's own list.
#import "ChannelSearch.h"
#import "ChannelSearchResponse.h"
#import "OpenLink.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"
#import "../../UI/Assets.h"
#import "../../YTKACE.h"
#import "../Downloads/DownloadLog.h"
#import <objc/message.h>
#import <objc/runtime.h>

static NSString * const YTKACEChannelSearchKey = @"YTKACE.Preference.Navigation.ChannelSearch";
// The channel page's Search tab.
static NSString * const YTKACEChannelSearchParams = @"EgZzZWFyY2jyBgQKAloA";
static NSString * const YTKACEMobileSiteVersion = @"2.20261220.01.00";
static const int YTKACEMobileSiteClient = 2;

static id YTKACEChannelSearchValue(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

static void YTKACEChannelSearchSet(id object, NSString *name, id value) {
    SEL selector = NSSelectorFromString(name);
    if ([object respondsToSelector:selector]) ((void (*)(id, SEL, id))objc_msgSend)(object, selector, value);
}

#pragma mark - Page

static UIViewController *YTKACEChannelSearchOwner(UIResponder *responder, NSString *name) {
    Class owner = NSClassFromString(name);
    while (responder != nil && ![responder isKindOfClass:owner]) responder = responder.nextResponder;
    return (UIViewController *)responder;
}

// The page a view belongs to. The top bar isn't inside its page: one parent holds both.
static UIViewController *YTKACEChannelSearchPage(UIView *view) {
    UIViewController *page = YTKACEChannelSearchOwner(view, @"YTBrowseViewController");
    if (page != nil) return page;
    Class pageClass = NSClassFromString(@"YTBrowseViewController");
    for (UIViewController *child in
         YTKACEChannelSearchOwner(view, @"YTHeaderContentComboViewController").childViewControllers) {
        if ([child isKindOfClass:pageClass]) return child;
    }
    return nil;
}

// The channel a page belongs to, or nil for other pages.
static NSString *YTKACEChannelID(UIViewController *page) {
    NSString *browseID = YTKACEChannelSearchValue(page, @"browseIdentifier");
    return [browseID isKindOfClass:NSString.class] && [browseID hasPrefix:@"UC"] ? browseID : nil;
}

// The channel to search from a page, or nil when the feature is off.
static NSString *YTKACEChannelSearchID(UIViewController *page) {
    return YTKACEFeatureEnabled(YTKACEChannelSearchKey) ? YTKACEChannelID(page) : nil;
}

// What a results page was opened to search for, or nil on the channel itself.
static NSString *YTKACEChannelSearchLast(UIViewController *page) {
    id endpoint = YTKACEChannelSearchValue(YTKACEChannelSearchValue(page, @"navigationEndpoint"), @"browseEndpoint");
    NSString *query = YTKACEChannelSearchValue(endpoint, @"query");
    return [query isKindOfClass:NSString.class] && query.length != 0 ? query : nil;
}

static UIView *YTKACEChannelSearchFind(UIView *view, NSString *name) {
    if ([NSStringFromClass(view.class) isEqualToString:name]) return view;
    for (UIView *child in view.subviews) {
        UIView *found = YTKACEChannelSearchFind(child, name);
        if (found != nil) return found;
    }
    return nil;
}

#pragma mark - Prompt

static NSString *YTKACEChannelSearchQuery(UITextField *field) {
    return [field.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static void YTKACEChannelSearchAsk(UIView *sender) {
    UIViewController *page = YTKACEChannelSearchPage(sender);
    NSString *channelID = YTKACEChannelSearchID(page);
    if (channelID == nil) return;
    NSString *last = YTKACEChannelSearchLast(page);
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:YTKACELocalized(@"Search Channel")
        message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = last;
        field.returnKeyType = UIReturnKeySearch;
        field.enablesReturnKeyAutomatically = YES;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.accessibilityLabel = YTKACELocalized(@"Search Channel");
    }];
    __weak UIAlertController *weakAlert = alert;
    __weak UIViewController *weakPage = page;
    [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Cancel")
                                              style:UIAlertActionStyleCancel handler:nil]];
    UIAlertAction *search = [UIAlertAction actionWithTitle:YTKACELocalized(@"Search")
                                                     style:UIAlertActionStyleDefault
                                                   handler:^(__unused UIAlertAction *action) {
        NSString *query = YTKACEChannelSearchQuery(weakAlert.textFields.firstObject);
        UIView *view = weakPage.view;
        if (query.length == 0 || view == nil) return;
        const BOOL sent = YTKACEOpenBrowsePage(channelID, YTKACEChannelSearchParams, query, view);
        YTKACEDebugLog(@"channelsearch", @"search sent=%d", sent);
    }];
    [alert addAction:search];
    alert.preferredAction = search;
    UITextField *field = alert.textFields.firstObject;
    search.enabled = YTKACEChannelSearchQuery(field).length != 0;
    __weak UIAlertAction *weakSearch = search;
    [field addAction:[UIAction actionWithHandler:^(UIAction *action) {
        weakSearch.enabled = YTKACEChannelSearchQuery((UITextField *)action.sender).length != 0;
    }] forControlEvents:UIControlEventEditingChanged];
    UIViewController *presenter = page;
    while (presenter.presentedViewController != nil) presenter = presenter.presentedViewController;
    // Typing replaces the last search.
    [presenter presentViewController:alert animated:YES completion:^{
        if (![field.text isEqual:last]) return;
        field.selectedTextRange = [field textRangeFromPosition:field.beginningOfDocument
                                                    toPosition:field.endOfDocument];
    }];
}

#pragma mark - Tab row

static IMP OriginalTabTitlesLayout;
static IMP OriginalTabsSetFrame;

static const CGFloat YTKACEChannelSearchButtonWidth = 56.0;
static const CGFloat YTKACEChannelSearchFade = 12.0;

static UIButton *YTKACEChannelSearchMakeButton(void) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.accessibilityIdentifier = @"YTKACE Channel Search";
    button.tintColor = UIColor.labelColor;
    [button setImage:[YTKACEYouTubeImage(@[@"youtube_outline_experimental/search_24pt",
                                           @"youtube_outline/search_24pt"], @"magnifyingglass")
        imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] forState:UIControlStateNormal];
    [button addAction:[UIAction actionWithHandler:^(UIAction *action) {
        YTKACEChannelSearchAsk((UIView *)action.sender);
    }] forControlEvents:UIControlEventTouchUpInside];
    return button;
}

static const void *YTKACEChannelSearchNarrow = &YTKACEChannelSearchNarrow;

static BOOL YTKACEChannelSearchRightToLeft(UIView *view) {
    return view.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
}

// YouTube gives the tabs the full row on every layout. Leaving room for the
// button here keeps their size from changing, which would scroll them back to
// the selected tab.
static void YTKACETabsSetFrame(UIView *receiver, SEL selector, CGRect frame) {
    UIView *row = receiver.superview;
    if (row != nil && objc_getAssociatedObject(receiver, YTKACEChannelSearchNarrow) != nil) {
        const CGFloat room = YTKACEChannelSearchButtonWidth - YTKACEChannelSearchFade;
        frame.origin.x = YTKACEChannelSearchRightToLeft(row) ? room : 0.0;
        frame.size.width = CGRectGetWidth(row.bounds) - room;
    }
    ((void (*)(id, SEL, CGRect))OriginalTabsSetFrame)(receiver, selector, frame);
}

// The tabs scroll next to the button and fade out before it.
static void YTKACETabTitlesLayout(UIView *receiver, SEL selector) {
    ((void (*)(id, SEL))OriginalTabTitlesLayout)(receiver, selector);
    static const void *buttonKey = &buttonKey;
    UIButton *button = objc_getAssociatedObject(receiver, buttonKey);
    UIView *tabs = nil;
    for (UIView *view in receiver.subviews) {
        if ([NSStringFromClass(view.class) isEqualToString:@"YTTabScrollingView"]) tabs = view;
    }
    // Some of YouTube's tab styles draw in the row itself and leave this view empty.
    UIView *content = YTKACEChannelSearchValue(receiver, @"contentView");
    const BOOL scrolls = tabs != nil && content != receiver && [content isDescendantOfView:tabs];
    UIViewController *page = YTKACEChannelSearchPage(receiver);
    const CGSize size = receiver.bounds.size;
    if (!scrolls || size.height <= 0.0 || size.width <= YTKACEChannelSearchButtonWidth * 2.0 ||
        YTKACEChannelSearchID(page) == nil || YTKACEChannelSearchLast(page) != nil) {
        if (button == nil) return;
        [button removeFromSuperview];
        if (tabs != nil) {
            tabs.layer.mask = nil;
            objc_setAssociatedObject(tabs, YTKACEChannelSearchNarrow, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            tabs.frame = receiver.bounds;
        }
        objc_setAssociatedObject(receiver, buttonKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    if (button == nil) {
        button = YTKACEChannelSearchMakeButton();
        objc_setAssociatedObject(receiver, buttonKey, button, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [receiver addSubview:button];
        YTKACEDebugLog(@"channelsearch", @"button added to the tab row");
    }
    button.accessibilityLabel = YTKACELocalized(@"Search Channel");
    const BOOL rightToLeft = YTKACEChannelSearchRightToLeft(receiver);
    const CGFloat buttonWidth = YTKACEChannelSearchButtonWidth;
    button.frame = CGRectMake(rightToLeft ? 0.0 : size.width - buttonWidth, 0.0, buttonWidth, size.height);
    objc_setAssociatedObject(tabs, YTKACEChannelSearchNarrow, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    tabs.frame = tabs.frame;
    const CGFloat tabsWidth = CGRectGetWidth(tabs.bounds);
    CAGradientLayer *fade = [tabs.layer.mask isKindOfClass:CAGradientLayer.class]
        ? (CAGradientLayer *)tabs.layer.mask : [CAGradientLayer layer];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    fade.frame = tabs.bounds;
    fade.colors = @[(id)UIColor.blackColor.CGColor, (id)UIColor.clearColor.CGColor];
    fade.startPoint = CGPointMake(rightToLeft ? YTKACEChannelSearchFade / tabsWidth
                                              : 1.0 - YTKACEChannelSearchFade / tabsWidth, 0.5);
    fade.endPoint = CGPointMake(rightToLeft ? 0.0 : 1.0, 0.5);
    tabs.layer.mask = fade;
    [CATransaction commit];
}

#pragma mark - Results page top bar

// The top bar stretches its title view over its whole height, so the box
// centers itself inside.
@interface YTKACEChannelSearchBox : UIControl
@property (nonatomic, strong) UILabel *label;
@property (nonatomic, strong) UIView *fill;
@end

@implementation YTKACEChannelSearchBox

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self == nil) return nil;
    _fill = [UIView new];
    _fill.userInteractionEnabled = NO;
    _fill.layer.cornerRadius = 18.0;
    _fill.layer.cornerCurve = kCACornerCurveContinuous;
    _fill.backgroundColor = UIColor.labelColor;
    _fill.alpha = 0.1;
    _label = [UILabel new];
    _label.font = [UIFont systemFontOfSize:16.0];
    _label.textColor = UIColor.labelColor;
    [self addSubview:_fill];
    [self addSubview:_label];
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitButton;
    self.accessibilityIdentifier = @"YTKACE Channel Search";
    [self addAction:[UIAction actionWithHandler:^(UIAction *action) {
        YTKACEChannelSearchAsk((UIView *)action.sender);
    }] forControlEvents:UIControlEventTouchUpInside];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.fill.frame = CGRectMake(0.0, CGRectGetMidY(self.bounds) - 18.0, CGRectGetWidth(self.bounds), 36.0);
    self.label.frame = CGRectInset(self.fill.frame, 14.0, 0.0);
}

- (BOOL)pointInside:(CGPoint)point withEvent:(__unused UIEvent *)event {
    return CGRectContainsPoint(CGRectInset(self.fill.frame, 0.0, -4.0), point);
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.fill.alpha = highlighted ? 0.2 : 0.1;
}

@end

void YTKACEChannelSearchUpdateTopBar(UIView *header) {
    SEL getter = NSSelectorFromString(@"customTitleView");
    SEL setter = NSSelectorFromString(@"setCustomTitleView:");
    if (![header respondsToSelector:getter] || ![header respondsToSelector:setter]) return;
    UIViewController *page = YTKACEChannelSearchPage(header);
    NSString *query = YTKACEChannelSearchID(page) != nil ? YTKACEChannelSearchLast(page) : nil;
    UIView *current = ((id (*)(id, SEL))objc_msgSend)(header, getter);
    YTKACEChannelSearchBox *box = [current isKindOfClass:YTKACEChannelSearchBox.class]
        ? (YTKACEChannelSearchBox *)current : nil;
    if (query == nil) {
        if (box != nil) ((void (*)(id, SEL, id))objc_msgSend)(header, setter, nil);
        return;
    }
    if (box == nil) {
        box = [YTKACEChannelSearchBox new];
        ((void (*)(id, SEL, id))objc_msgSend)(header, setter, box);
        YTKACEDebugLog(@"channelsearch", @"search box added to the top bar");
    }
    box.label.text = query;
    box.accessibilityLabel = YTKACELocalized(@"Search Channel");
    box.accessibilityValue = query;
}

void YTKACEChannelSearchPageAppeared(UIViewController *page) {
    if (YTKACEChannelID(page) == nil) return;
    [YTKACEChannelSearchFind(page.view, @"YTTabTitlesView") setNeedsLayout];
    UIViewController *parent = YTKACEChannelSearchOwner(page, @"YTHeaderContentComboViewController");
    UIView *header = parent != nil ? YTKACEChannelSearchFind(parent.view, @"YTHeaderView") : nil;
    if (header != nil) YTKACEChannelSearchUpdateTopBar(header);
    YTKACEDebugLog(@"channelsearch", @"page appeared, top bar=%d results=%d",
                   header != nil, YTKACEChannelSearchLast(page) != nil);
}

__attribute__((constructor)) static void YTKACEInstallChannelSearch(void) {
    YTKACEInstallInstanceHook(@"YTTabTitlesView", @"layoutSubviews",
                              (IMP)YTKACETabTitlesLayout, &OriginalTabTitlesLayout);
    YTKACEInstallInstanceHook(@"YTTabScrollingView", @"setFrame:",
                              (IMP)YTKACETabsSetFrame, &OriginalTabsSetFrame);
}

#pragma mark - Request

// The token for a later page of results names its list: browse-feed<channel>search.
static BOOL YTKACEIsChannelSearchToken(NSString *token) {
    if (![token isKindOfClass:NSString.class] || token.length == 0) return NO;
    NSString *base64 = token.stringByRemovingPercentEncoding ?: token;
    base64 = [[base64 stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
        stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    while (base64.length % 4 != 0) base64 = [base64 stringByAppendingString:@"="];
    NSData *data = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
    if (data == nil) return NO;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    return [text rangeOfString:@"browse-feedUC[A-Za-z0-9_-]{22}search"
                       options:NSRegularExpressionSearch].location != NSNotFound;
}

void YTKACEPrepareChannelSearchRequest(id request) {
    if (!YTKACEFeatureEnabled(YTKACEChannelSearchKey)) return;
    const BOOL search = [YTKACEChannelSearchValue(request, @"params") isEqual:YTKACEChannelSearchParams] &&
        [YTKACEChannelSearchValue(request, @"query") length] != 0;
    if (!search && !YTKACEIsChannelSearchToken(YTKACEChannelSearchValue(request, @"continuation"))) return;
    id context = YTKACEChannelSearchValue(request, @"context");
    id client = YTKACEChannelSearchValue(context, @"client");
    if (client == nil ||
        [YTKACEChannelSearchValue(client, @"clientVersion") isEqual:YTKACEMobileSiteVersion]) return;
    // Only the language, country and Restricted Mode go along: nothing about
    // the account or device.
    id site = [[client class] new];
    SEL setName = NSSelectorFromString(@"setClientName:");
    if (![site respondsToSelector:setName]) return;
    ((void (*)(id, SEL, int))objc_msgSend)(site, setName, YTKACEMobileSiteClient);
    YTKACEChannelSearchSet(site, @"setClientVersion:", YTKACEMobileSiteVersion);
    YTKACEChannelSearchSet(site, @"setHl:", YTKACEChannelSearchValue(client, @"hl"));
    YTKACEChannelSearchSet(site, @"setGl:", YTKACEChannelSearchValue(client, @"gl"));
    id siteContext = [[context class] new];
    YTKACEChannelSearchSet(siteContext, @"setClient:", site);
    id user = YTKACEChannelSearchValue(context, @"user");
    SEL restricted = NSSelectorFromString(@"enableSafetyMode");
    SEL setRestricted = NSSelectorFromString(@"setEnableSafetyMode:");
    if ([user respondsToSelector:restricted] && [user respondsToSelector:setRestricted] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(user, restricted)) {
        id siteUser = [[user class] new];
        ((void (*)(id, SEL, BOOL))objc_msgSend)(siteUser, setRestricted, YES);
        YTKACEChannelSearchSet(siteContext, @"setUser:", siteUser);
    }
    YTKACEChannelSearchSet(request, @"setContext:", siteContext);
    YTKACEChannelSearchSet(request, @"setBrowseNotificationParams:", nil);
    YTKACEChannelSearchSet(request, @"setInstalledSharingServiceIdsArray:", nil);
    SEL clearStatus = NSSelectorFromString(@"setHasInlineSettingStatus:");
    if ([request respondsToSelector:clearStatus]) ((void (*)(id, SEL, BOOL))objc_msgSend)(request, clearStatus, NO);
    YTKACEDebugLog(@"channelsearch", @"request changed, next page=%d", !search);
}

// The HTTP request is signed and labeled for the app; these have to go with
// the site's request body or YouTube may refuse it.
void YTKACEMatchChannelSearchHeaders(NSMutableURLRequest *request, NSString *field) {
    static NSDictionary<NSString *, NSString *> *headers;    // an empty value removes the header
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        headers = @{
            @"x-youtube-client-name": [NSString stringWithFormat:@"%d", YTKACEMobileSiteClient],
            @"x-youtube-client-version": YTKACEMobileSiteVersion,
            @"authorization": @"",
            @"x-goog-pageid": @"",
            @"x-goog-visitor-id": @"",
            @"x-youtube-datasync-id": @"",
            @"x-youtube-delegated-child": @"",
            @"x-youtube-account-static-config-data": @"",
            @"x-youtube-account-static-hash-data": @"",
            @"x-youtube-account-dynamic-hash-data": @"",
            @"x-youtube-cold-config-data": @"",
            @"x-youtube-cold-hash-data": @"",
            @"x-youtube-hot-hash-data": @"",
            @"cookie": @"",
        };
    });
    if (field != nil && headers[field.lowercaseString] == nil) return;
    if (![request.URL.path hasSuffix:@"/browse"]) return;
    // The app compresses longer requests before it signs them. By then the
    // version can't be found in the body, but the header has it.
    if (![[request valueForHTTPHeaderField:@"X-Youtube-Client-Version"] isEqualToString:YTKACEMobileSiteVersion]) {
        NSData *body = request.HTTPBody;
        NSData *version = [YTKACEMobileSiteVersion dataUsingEncoding:NSUTF8StringEncoding];
        if (body.length == 0 ||
            [body rangeOfData:version options:0 range:NSMakeRange(0, body.length)].location == NSNotFound) return;
    }
    request.HTTPShouldHandleCookies = NO;
    for (NSString *name in headers) {
        NSString *current = [request valueForHTTPHeaderField:name];
        NSString *wanted = headers[name];
        if (current == nil || [current isEqualToString:wanted]) continue;
        [request setValue:wanted.length != 0 ? wanted : nil forHTTPHeaderField:name];
        YTKACEDebugLog(@"channelsearch", @"header %@ %@", name, wanted.length != 0 ? @"changed" : @"removed");
    }
}

#pragma mark - Response

NSData *YTKACEChannelSearchResponse(NSData *data) {
    const char *version = YTKACEMobileSiteVersion.UTF8String;
    if (data.length == 0 || memmem(data.bytes, data.length, version, strlen(version)) == NULL) return data;
    std::string response((const char *)data.bytes, data.length);
    const char *unavailable = YTKACELocalized(@"This channel can't be searched.").UTF8String;
    const bool changed = YTKACEChannelSearch::Rewrite(response, version, unavailable ?: "");
    YTKACEDebugLog(@"channelsearch", @"response %lu -> %lu bytes, changed=%d",
                   (unsigned long)data.length, (unsigned long)response.size(), changed);
    return changed ? [NSData dataWithBytes:response.data() length:response.size()] : data;
}
