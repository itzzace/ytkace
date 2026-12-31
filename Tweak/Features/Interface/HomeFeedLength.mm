#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"

#import <objc/message.h>
#import <objc/runtime.h>

// Home Feed Length and Disable Pull to Refresh on Home.
//
// YTInnerTubeFeedControllerDataSource takes every response of a feed: the first
// load, the next page and a refresh. YouTube asks it for nextContinuationData
// before it loads more, so once Home has its pages that answers nil.

static IMP OriginalParseFeedNode;
static IMP OriginalNextContinuationData;
static IMP OriginalContinuationRequest;
static IMP OriginalSetPullRefresh;
static IMP OriginalListDidAppear;

// Pages the data source holds since its last fresh load.
static const void *YTKACEFeedPagesKey = &YTKACEFeedPagesKey;
// Set while the newest request is for the next page and not for a refresh.
static const void *YTKACEFeedAppendsKey = &YTKACEFeedAppendsKey;
// Whether YouTube itself wants pull to refresh on a list.
static const void *YTKACEPullWantedKey = &YTKACEPullWantedKey;

static id YTKACEFeedObject(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

static void YTKACEFeedSet(id object, const void *key, NSInteger value) {
    objc_setAssociatedObject(object, key, @(value), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static NSInteger YTKACEFeedGet(id object, const void *key) {
    return [objc_getAssociatedObject(object, key) integerValue];
}

// The page a continuation loads, such as FEwhat_to_watch: its token is base64
// with the browse ID in plain text.
static NSString *YTKACEContinuationBrowseID(id continuation) {
    NSString *token = YTKACEFeedObject(continuation, @"continuation");
    if (![token isKindOfClass:NSString.class]) return nil;
    token = [token stringByRemovingPercentEncoding] ?: token;
    token = [[token stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
        stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    token = [token stringByPaddingToLength:(token.length + 3) / 4 * 4 withString:@"=" startingAtIndex:0];
    NSData *data = [[NSData alloc] initWithBase64EncodedString:token options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (data == nil) return nil;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    NSRange range = [text rangeOfString:@"FE[a-z_]{6,}" options:NSRegularExpressionSearch];
    return range.length == 0 ? nil : [text substringWithRange:range];
}

// The continuation comes first: Home can hold a Subscriptions tab under the same
// controller. Without a readable one the page the controller sits in decides.
static BOOL YTKACEIsHomeFeed(id continuation, id controller) {
    NSString *browseID = YTKACEContinuationBrowseID(continuation);
    while (browseID.length == 0 && controller != nil) {
        id value = YTKACEFeedObject(controller, @"browseID") ?: YTKACEFeedObject(controller, @"browseIdentifier");
        if ([value isKindOfClass:NSString.class]) browseID = value;
        controller = YTKACEFeedObject(controller, @"parentViewController");
    }
    return [browseID isEqual:@"FEwhat_to_watch"] || [browseID isEqual:@"FEmini_feed_what_to_watch"];
}

#pragma mark - Home Feed Length

static id YTKACENextContinuationData(id receiver, SEL selector) {
    id next = ((id (*)(id, SEL))OriginalNextContinuationData)(receiver, selector);
    const NSInteger limit = YTKACEMasterEnabled()
        ? [YTKACEPreferenceObject(@"YTKACE.Preference.Feed.HomePageLimit") integerValue] : 0;
    if (next == nil || limit <= 0 || YTKACEFeedGet(receiver, YTKACEFeedPagesKey) < limit) return next;
    // Shelves inside a feed page through a data source of their own.
    id delegate = YTKACEFeedObject(receiver, @"delegate");
    if (![receiver isMemberOfClass:NSClassFromString(@"YTInnerTubeFeedControllerDataSource")] ||
        [delegate isKindOfClass:NSClassFromString(@"YTSectionListContinuationControllerBlock")]) return next;
    return YTKACEIsHomeFeed(next, delegate) ? nil : next;
}

// Called with the token of each request, so the response can be told apart.
static id YTKACEContinuationRequest(id receiver, SEL selector, NSString *token, id tracking) {
    id next = ((id (*)(id, SEL))OriginalNextContinuationData)(receiver, NSSelectorFromString(@"nextContinuationData"));
    YTKACEFeedSet(receiver, YTKACEFeedAppendsKey,
                  token != nil && [YTKACEFeedObject(next, @"yt_continuationToken") isEqual:token]);
    return ((id (*)(id, SEL, id, id))OriginalContinuationRequest)(receiver, selector, token, tracking);
}

static void YTKACEParseFeedNode(id receiver, SEL selector, id node, NSUInteger strategy) {
    ((void (*)(id, SEL, id, NSUInteger))OriginalParseFeedNode)(receiver, selector, node, strategy);
    // Other strategies are timed and triggered updates that keep the next page.
    if (strategy != 0) return;
    NSInteger pages = YTKACEFeedGet(receiver, YTKACEFeedAppendsKey) ? YTKACEFeedGet(receiver, YTKACEFeedPagesKey) : 0;
    // A tab that isn't loaded yet starts empty and gets its first page as the next one.
    if (node != nil && [YTKACEFeedObject(receiver, @"contents") count] != 0) pages++;
    YTKACEFeedSet(receiver, YTKACEFeedPagesKey, pages);
    YTKACEFeedSet(receiver, YTKACEFeedAppendsKey, NO);
}

#pragma mark - Disable Pull to Refresh on Home

// YouTube turns the gesture on for each list. Tapping the Home tab doesn't need it.
static void YTKACESetPullRefresh(id receiver, SEL selector, BOOL enabled) {
    YTKACEFeedSet(receiver, YTKACEPullWantedKey, enabled);
    // A feed without a next page still has the one to reload.
    id source = YTKACEFeedObject(receiver, @"sectionsDataSource");
    id continuation = YTKACEFeedObject(source, @"nextContinuationData") ?:
        YTKACEFeedObject(source, @"reloadContinuationData");
    const BOOL blocked = YTKACEFeatureEnabled(@"YTKACE.Preference.Feed.HomePullToRefreshDisabled") &&
        YTKACEIsHomeFeed(continuation, receiver);
    ((void (*)(id, SEL, BOOL))OriginalSetPullRefresh)(receiver, selector, enabled && !blocked);
}

// Applies a changed setting when the list comes back, without a restart.
static void YTKACEListDidAppear(id receiver, SEL selector, BOOL animated) {
    if (YTKACEFeedGet(receiver, YTKACEPullWantedKey)) {
        YTKACESetPullRefresh(receiver, NSSelectorFromString(@"setPullRefreshEnabled:"), YES);
    }
    ((void (*)(id, SEL, BOOL))OriginalListDidAppear)(receiver, selector, animated);
}

__attribute__((constructor)) static void YTKACEInstallHomeFeed(void) {
    NSString *source = @"YTInnerTubeFeedControllerDataSource", *list = @"YTCollectionViewController";
    // Without the getter there is nothing to count for.
    if (!YTKACEInstallInstanceHook(source, @"nextContinuationData",
                                   (IMP)YTKACENextContinuationData, &OriginalNextContinuationData)) return;
    YTKACEInstallInstanceHook(source, @"continuationRequestWithToken:clickTrackingParams:",
                              (IMP)YTKACEContinuationRequest, &OriginalContinuationRequest);
    YTKACEInstallInstanceHook(source, @"parseFeedNode:withContinuationUpdateStrategy:",
                              (IMP)YTKACEParseFeedNode, &OriginalParseFeedNode);
    if (!YTKACEInstallInstanceHook(list, @"setPullRefreshEnabled:",
                                   (IMP)YTKACESetPullRefresh, &OriginalSetPullRefresh)) return;
    YTKACEInstallInstanceHook(list, @"viewDidAppear:", (IMP)YTKACEListDidAppear, &OriginalListDidAppear);
}
