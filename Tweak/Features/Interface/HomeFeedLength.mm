#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"

#import <objc/message.h>
#import <objc/runtime.h>

// Home Feed Length: Home stops loading more after the chosen number of pages.
//
// Every feed list has a YTInnerTubeFeedControllerDataSource. It takes each
// response in parseFeedNode:withContinuationUpdateStrategy:, for the first load,
// the next page and pull to refresh alike, and keeps the continuation of the next
// page. YouTube asks nextContinuationData before it loads more, so once Home has
// its pages that says there is no next page. The rest of the feed is untouched.
//
// Disable Pull to Refresh on Home: YouTube turns the gesture on for each list
// with setPullRefreshEnabled:, so Home gets NO there. Tapping the Home tab
// refreshes without the gesture and keeps working.

static NSString *const YTKACEHomePageLimitKey = @"YTKACE.Preference.Feed.HomePageLimit";

static NSString *const YTKACEHomePullDisabledKey = @"YTKACE.Preference.Feed.HomePullToRefreshDisabled";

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

static NSInteger YTKACEHomePageLimit(void) {
    if (!YTKACEMasterEnabled()) return 0;
    id value = YTKACEPreferenceObject(YTKACEHomePageLimitKey);
    NSInteger limit = [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : 0;
    return limit > 0 ? limit : 0;
}

static id YTKACEFeedObject(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

// The token YouTube sends for a continuation. It isn't always the plain field.
static NSString *YTKACEContinuationToken(id continuation) {
    NSString *token = YTKACEFeedObject(continuation, @"yt_continuationToken");
    if (![token isKindOfClass:NSString.class] || token.length == 0) {
        token = YTKACEFeedObject(continuation, @"continuation");
    }
    return [token isKindOfClass:NSString.class] ? token : nil;
}

#pragma mark - Which feed

static BOOL YTKACEIsHomeBrowseID(NSString *browseID) {
    return [browseID isEqualToString:@"FEwhat_to_watch"] ||
        [browseID isEqualToString:@"FEmini_feed_what_to_watch"];
}

static BOOL YTKACEReadVarint(const uint8_t *bytes, NSUInteger length, NSUInteger *offset, uint64_t *value) {
    uint64_t result = 0;
    for (NSUInteger shift = 0; shift < 64 && *offset < length; shift += 7) {
        const uint8_t byte = bytes[(*offset)++];
        result |= (uint64_t)(byte & 0x7f) << shift;
        if ((byte & 0x80) == 0) {
            *value = result;
            return YES;
        }
    }
    return NO;
}

// The page a browse continuation belongs to, such as FEwhat_to_watch. The token
// is base64 of field 80226972, a message with the browse ID in field 2.
static NSString *YTKACETokenBrowseID(NSString *token) {
    if (![token isKindOfClass:NSString.class] || token.length < 8) return nil;
    NSString *base64 = [token stringByRemovingPercentEncoding] ?: token;
    base64 = [[base64 stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
        stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    while (base64.length % 4 != 0) base64 = [base64 stringByAppendingString:@"="];
    NSData *data = [[NSData alloc] initWithBase64EncodedString:base64
                                                       options:NSDataBase64DecodingIgnoreUnknownCharacters];
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    const NSUInteger length = data.length;
    NSUInteger offset = 0;
    uint64_t tag = 0, size = 0;
    if (!YTKACEReadVarint(bytes, length, &offset, &tag) || tag != ((80226972ULL << 3) | 2)) return nil;
    if (!YTKACEReadVarint(bytes, length, &offset, &size)) return nil;
    if (!YTKACEReadVarint(bytes, length, &offset, &tag) || tag != ((2 << 3) | 2)) return nil;
    if (!YTKACEReadVarint(bytes, length, &offset, &size) || size == 0 || size > length - offset) return nil;
    return [[NSString alloc] initWithBytes:bytes + offset length:(NSUInteger)size encoding:NSUTF8StringEncoding];
}

// The browse ID of the page a feed controller sits in.
static NSString *YTKACEControllerBrowseID(id controller) {
    for (NSUInteger depth = 0; controller != nil && depth < 12; depth++) {
        for (NSString *name in @[@"browseID", @"browseIdentifier"]) {
            id value = YTKACEFeedObject(controller, name);
            if ([value isKindOfClass:NSString.class] && [value length] != 0) return value;
        }
        controller = YTKACEFeedObject(controller, @"parentViewController");
    }
    return nil;
}

// The page a continuation loads, if its token says so.
static NSString *YTKACEContinuationBrowseID(id continuation) {
    // YouTube can send a request key that says nothing about the page.
    return YTKACETokenBrowseID(YTKACEFeedObject(continuation, @"continuation")) ?:
        YTKACETokenBrowseID(YTKACEContinuationToken(continuation));
}

// The token comes first: Home can hold a Subscriptions tab under the same
// controller, and that tab's next page names FEsubscriptions.
static BOOL YTKACELoadsMoreOfHome(id source, id continuation) {
    // Shelves inside a feed page through their own data source.
    if (![source isMemberOfClass:NSClassFromString(@"YTInnerTubeFeedControllerDataSource")]) return NO;
    id delegate = YTKACEFeedObject(source, @"delegate");
    Class shelf = NSClassFromString(@"YTSectionListContinuationControllerBlock");
    if (shelf != Nil && [delegate isKindOfClass:shelf]) return NO;
    return YTKACEIsHomeBrowseID(YTKACEContinuationBrowseID(continuation) ?: YTKACEControllerBrowseID(delegate));
}

#pragma mark - Counting

static NSInteger YTKACEFeedPages(id source) {
    return [objc_getAssociatedObject(source, YTKACEFeedPagesKey) integerValue];
}

static id YTKACEOriginalNext(id source) {
    return ((id (*)(id, SEL))OriginalNextContinuationData)(source, NSSelectorFromString(@"nextContinuationData"));
}

// Called with the token of each request, so the response can be told apart.
static id YTKACEContinuationRequest(id receiver, SEL selector, NSString *token, id tracking) {
    NSString *next = YTKACEContinuationToken(YTKACEOriginalNext(receiver));
    const BOOL appends = token != nil && [next isEqual:token];
    objc_setAssociatedObject(receiver, YTKACEFeedAppendsKey, @(appends), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return ((id (*)(id, SEL, id, id))OriginalContinuationRequest)(receiver, selector, token, tracking);
}

static void YTKACEParseFeedNode(id receiver, SEL selector, id node, NSUInteger strategy) {
    ((void (*)(id, SEL, id, NSUInteger))OriginalParseFeedNode)(receiver, selector, node, strategy);
    // Other strategies are timed and triggered updates that keep the next page.
    if (strategy != 0) return;
    const BOOL appends = [objc_getAssociatedObject(receiver, YTKACEFeedAppendsKey) boolValue];
    objc_setAssociatedObject(receiver, YTKACEFeedAppendsKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSInteger pages = appends ? YTKACEFeedPages(receiver) : 0;
    // A tab that isn't loaded yet starts empty and gets its first page as the
    // next one.
    id contents = node != nil ? YTKACEFeedObject(receiver, @"contents") : nil;
    if ([contents isKindOfClass:NSArray.class] && [contents count] != 0) pages++;
    objc_setAssociatedObject(receiver, YTKACEFeedPagesKey, @(pages), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    YTKACEDebugLog(@"homelimit", @"feed has %ld page(s), limit %ld, %@, token %@, controller %@",
                   (long)pages, (long)YTKACEHomePageLimit(), appends ? @"next page" : @"fresh",
                   YTKACETokenBrowseID(YTKACEContinuationToken(YTKACEOriginalNext(receiver))),
                   YTKACEControllerBrowseID(YTKACEFeedObject(receiver, @"delegate")));
}

static id YTKACENextContinuationData(id receiver, SEL selector) {
    id next = ((id (*)(id, SEL))OriginalNextContinuationData)(receiver, selector);
    if (next == nil) return nil;
    const NSInteger limit = YTKACEHomePageLimit();
    if (limit <= 0 || YTKACEFeedPages(receiver) < limit) return next;
    return YTKACELoadsMoreOfHome(receiver, next) ? nil : next;
}

#pragma mark - Pull to refresh

static BOOL YTKACEBlocksPull(id controller) {
    if (!YTKACEFeatureEnabled(YTKACEHomePullDisabledKey)) return NO;
    id source = YTKACEFeedObject(controller, @"sectionsDataSource");
    NSString *browseID = nil;
    // A feed that fits on one page has no next page, only the one to reload.
    for (NSString *name in @[@"nextContinuationData", @"reloadContinuationData"]) {
        browseID = browseID ?: YTKACEContinuationBrowseID(YTKACEFeedObject(source, name));
    }
    return YTKACEIsHomeBrowseID(browseID ?: YTKACEControllerBrowseID(controller));
}

static void YTKACESetPullRefresh(id receiver, SEL selector, BOOL enabled) {
    objc_setAssociatedObject(receiver, YTKACEPullWantedKey, @(enabled), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ((void (*)(id, SEL, BOOL))OriginalSetPullRefresh)(receiver, selector, enabled && !YTKACEBlocksPull(receiver));
}

// Applies a changed setting when the list comes back, without a restart.
static void YTKACEListDidAppear(id receiver, SEL selector, BOOL animated) {
    if ([objc_getAssociatedObject(receiver, YTKACEPullWantedKey) boolValue]) {
        ((void (*)(id, SEL, BOOL))OriginalSetPullRefresh)(
            receiver, NSSelectorFromString(@"setPullRefreshEnabled:"), !YTKACEBlocksPull(receiver));
    }
    ((void (*)(id, SEL, BOOL))OriginalListDidAppear)(receiver, selector, animated);
}

__attribute__((constructor)) static void YTKACEInstallHomePullToRefresh(void) {
    NSString *list = @"YTCollectionViewController";
    if (!YTKACEInstallInstanceHook(list, @"setPullRefreshEnabled:",
                                   (IMP)YTKACESetPullRefresh, &OriginalSetPullRefresh)) return;
    YTKACEInstallInstanceHook(list, @"viewDidAppear:", (IMP)YTKACEListDidAppear, &OriginalListDidAppear);
}

__attribute__((constructor)) static void YTKACEInstallHomeFeedLength(void) {
    NSString *source = @"YTInnerTubeFeedControllerDataSource";
    // Without the getter there is nothing to count for, and the others use it.
    if (!YTKACEInstallInstanceHook(source, @"nextContinuationData",
                                   (IMP)YTKACENextContinuationData, &OriginalNextContinuationData)) return;
    YTKACEInstallInstanceHook(source, @"continuationRequestWithToken:clickTrackingParams:",
                              (IMP)YTKACEContinuationRequest, &OriginalContinuationRequest);
    YTKACEInstallInstanceHook(source, @"parseFeedNode:withContinuationUpdateStrategy:",
                              (IMP)YTKACEParseFeedNode, &OriginalParseFeedNode);
}
