#import "HomeFeedLength.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"
#import <objc/message.h>
#import <objc/runtime.h>

static NSString *const YTKACEHomePageLimitKey = @"YTKACE.Preference.Feed.HomePageLimit";
static NSString *const YTKACEHomeBrowseID = @"FEwhat_to_watch";
static NSString *const YTKACEHomeMiniBrowseID = @"FEmini_feed_what_to_watch";

static BOOL YTKACEIsHomeBrowseID(NSString *browseID) {
    return [browseID isEqualToString:YTKACEHomeBrowseID] || [browseID isEqualToString:YTKACEHomeMiniBrowseID];
}

// Pages Home has asked for since its last fresh load, and whether the response
// to the newest request is the last one allowed.
static NSInteger YTKACEHomePages;
static NSTimeInterval YTKACEHomeRequestTime;
static NSString *YTKACEHomeLastToken;
static NSMutableSet<NSString *> *YTKACEHomeReloadTokens;

static NSInteger YTKACEHomePageLimit(void) {
    if (!YTKACEMasterEnabled()) return 0;
    id value = YTKACEPreferenceObject(YTKACEHomePageLimitKey);
    NSInteger limit = [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : 0;
    return limit > 0 ? limit : 0;
}

static NSObject *YTKACEHomeFeedLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lock = [NSObject new];
        YTKACEHomeReloadTokens = [NSMutableSet set];
    });
    return lock;
}

#pragma mark - Protobuf walking

// One message-typed field of a protobuf class, with the selectors needed to
// read it without creating empty values on the way.
@interface YTKACEHomeField : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) SEL getter;
@property (nonatomic) SEL hasGetter;
@property (nonatomic) SEL hasSetter;
@property (nonatomic) SEL valueSetter;
@property (nonatomic) SEL countGetter;
@property (nonatomic) BOOL repeated;
@end

@implementation YTKACEHomeField
@end

static NSString *YTKACECapitalized(NSString *name) {
    if (name.length == 0) return name;
    return [[[name substringToIndex:1] uppercaseString] stringByAppendingString:[name substringFromIndex:1]];
}

static id YTKACEKVC(id object, NSString *key) {
    @try {
        return [object valueForKey:key];
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static NSArray<YTKACEHomeField *> *YTKACEMessageFields(Class cls) {
    static NSMapTable *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSMapTable strongToStrongObjectsMapTable];
    });
    @synchronized (cache) {
        NSArray *cached = [cache objectForKey:(id)cls];
        if (cached != nil) return cached;
    }

    NSMutableArray<YTKACEHomeField *> *result = [NSMutableArray array];
    SEL descriptorSel = NSSelectorFromString(@"descriptor");
    id descriptor = [cls respondsToSelector:descriptorSel]
        ? ((id (*)(id, SEL))objc_msgSend)(cls, descriptorSel) : nil;
    NSArray *fields = [YTKACEKVC(descriptor, @"fields") isKindOfClass:NSArray.class]
        ? YTKACEKVC(descriptor, @"fields") : nil;
    for (id field in fields) {
        if (YTKACEKVC(field, @"msgClass") == nil) continue;
        NSString *name = YTKACEKVC(field, @"name");
        if (![name isKindOfClass:NSString.class] || name.length == 0) continue;
        // GPBFieldTypeSingle = 0, Repeated = 1, Map = 2.
        NSInteger fieldType = [YTKACEKVC(field, @"fieldType") integerValue];
        if (fieldType == 2) continue;
        YTKACEHomeField *entry = [YTKACEHomeField new];
        entry.name = name;
        entry.getter = NSSelectorFromString(name);
        entry.repeated = fieldType == 1;
        if (![cls instancesRespondToSelector:entry.getter]) continue;
        if (entry.repeated) {
            SEL count = NSSelectorFromString([name stringByAppendingString:@"_Count"]);
            if ([cls instancesRespondToSelector:count]) entry.countGetter = count;
        } else {
            NSString *capital = YTKACECapitalized(name);
            SEL has = NSSelectorFromString([@"has" stringByAppendingString:capital]);
            SEL setHas = NSSelectorFromString([NSString stringWithFormat:@"setHas%@:", capital]);
            SEL setValue = NSSelectorFromString([NSString stringWithFormat:@"set%@:", capital]);
            if (![cls instancesRespondToSelector:has]) continue;
            entry.hasGetter = has;
            if ([cls instancesRespondToSelector:setHas]) entry.hasSetter = setHas;
            if ([cls instancesRespondToSelector:setValue]) entry.valueSetter = setValue;
        }
        [result addObject:entry];
    }
    @synchronized (cache) {
        [cache setObject:result forKey:(id)cls];
    }
    return result;
}

static BOOL YTKACEIsMessage(id object) {
    static Class messageClass;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        messageClass = NSClassFromString(@"GPBMessage");
    });
    return object != nil && messageClass != Nil && [object isKindOfClass:messageClass];
}

static NSArray *YTKACESetExtensions(id message) {
    SEL selector = NSSelectorFromString(@"extensionsCurrentlySet");
    if (![message respondsToSelector:selector]) return nil;
    id value = ((id (*)(id, SEL))objc_msgSend)(message, selector);
    return [value isKindOfClass:NSArray.class] ? value : nil;
}

static id YTKACEExtensionValue(id message, id extension) {
    SEL selector = NSSelectorFromString(@"getExtension:");
    if (![message respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)(message, selector, extension);
}

static BOOL YTKACEHasField(id message, NSString *name) {
    SEL selector = NSSelectorFromString([@"has" stringByAppendingString:YTKACECapitalized(name)]);
    return [message respondsToSelector:selector] && ((BOOL (*)(id, SEL))objc_msgSend)(message, selector);
}

static BOOL YTKACEIsContinuationItemName(NSString *name) {
    return [name rangeOfString:@"ContinuationItemRenderer" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

// A feed entry whose only job is to load the next page when it scrolls into view.
static BOOL YTKACEIsContinuationItem(id element) {
    if (!YTKACEIsMessage(element)) return NO;
    if (YTKACEIsContinuationItemName(NSStringFromClass([element class]))) return YES;
    if (YTKACEHasField(element, @"continuationItemRenderer")) return YES;
    for (id extension in YTKACESetExtensions(element)) {
        Class msgClass = YTKACEKVC(extension, @"msgClass");
        if (msgClass != Nil && YTKACEIsContinuationItemName(NSStringFromClass(msgClass))) return YES;
    }
    return NO;
}

// A continuations entry that points at the next page and not at a reload.
static BOOL YTKACEIsNextOnlyContinuation(id element) {
    if (!YTKACEIsMessage(element)) return NO;
    if ([NSStringFromClass([element class]) rangeOfString:@"Continuation"].location == NSNotFound) return NO;
    return YTKACEHasField(element, @"nextContinuationData") &&
        !YTKACEHasField(element, @"reloadContinuationData");
}

#pragma mark - Continuation owner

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

// The first continuation token in a continuation entry.
static NSString *YTKACEContinuationToken(id message, NSUInteger depth) {
    if (!YTKACEIsMessage(message) || depth > 8) return nil;
    for (NSString *name in @[@"continuation", @"token"]) {
        if (!YTKACEHasField(message, name)) continue;
        id value = YTKACEKVC(message, name);
        if ([value isKindOfClass:NSString.class] && [value length] != 0) return value;
    }
    for (YTKACEHomeField *field in YTKACEMessageFields([message class])) {
        if (field.repeated || !((BOOL (*)(id, SEL))objc_msgSend)(message, field.hasGetter)) continue;
        NSString *token = YTKACEContinuationToken(
            ((id (*)(id, SEL))objc_msgSend)(message, field.getter), depth + 1);
        if (token != nil) return token;
    }
    for (id extension in YTKACESetExtensions(message)) {
        if (YTKACEKVC(extension, @"msgClass") == nil) continue;
        NSString *token = YTKACEContinuationToken(YTKACEExtensionValue(message, extension), depth + 1);
        if (token != nil) return token;
    }
    return nil;
}

// 1 when a continuation loads more of Home, -1 for another feed, 0 when the
// token can't be read.
static NSInteger YTKACEContinuationOwner(id continuation) {
    NSString *browseID = YTKACETokenBrowseID(YTKACEContinuationToken(continuation, 0));
    if (browseID == nil) return 0;
    return YTKACEIsHomeBrowseID(browseID) ? 1 : -1;
}

typedef struct {
    BOOL strip;
    // Set when only the token can tell that this is Home.
    BOOL homeTokensOnly;
    // Owner of the page, from its continuations.
    NSInteger owner;
    NSUInteger removed;
    NSUInteger visited;
} YTKACEHomeWalk;

static void YTKACEWalkMessage(id message, YTKACEHomeWalk *walk, NSUInteger depth);

// Notes who a next-page continuation belongs to and says whether to remove it.
// Home can hold a Subscriptions tab under the same controller. Its next page
// names FEsubscriptions, so it stays.
static BOOL YTKACEWalkDrops(id continuation, YTKACEHomeWalk *walk) {
    const NSInteger owner = YTKACEContinuationOwner(continuation);
    if (owner != 0 && walk->owner != 1) walk->owner = owner;
    return walk->strip && (owner > 0 || (owner == 0 && !walk->homeTokensOnly));
}

static void YTKACEWalkArray(NSArray *array, YTKACEHomeWalk *walk, NSUInteger depth) {
    if (![array isKindOfClass:NSArray.class] || array.count == 0) return;
    if ([array isKindOfClass:NSMutableArray.class]) {
        NSIndexSet *drop = [array indexesOfObjectsPassingTest:
            ^BOOL(id element, __unused NSUInteger index, __unused BOOL *stop) {
            return (YTKACEIsContinuationItem(element) || YTKACEIsNextOnlyContinuation(element)) &&
                YTKACEWalkDrops(element, walk);
        }];
        if (drop.count != 0) {
            [(NSMutableArray *)array removeObjectsAtIndexes:drop];
            walk->removed += drop.count;
        }
    }
    for (id element in [array copy]) YTKACEWalkMessage(element, walk, depth + 1);
}

static void YTKACENoteReloadToken(id data) {
    id token = YTKACEKVC(data, @"continuation");
    if (![token isKindOfClass:NSString.class] || [token length] == 0) return;
    @synchronized (YTKACEHomeFeedLock()) {
        if (YTKACEHomeReloadTokens.count > 64) [YTKACEHomeReloadTokens removeAllObjects];
        [YTKACEHomeReloadTokens addObject:token];
    }
}

static void YTKACEWalkMessage(id message, YTKACEHomeWalk *walk, NSUInteger depth) {
    if (!YTKACEIsMessage(message) || depth > 64 || walk->visited > 50000) return;
    walk->visited++;
    for (YTKACEHomeField *field in YTKACEMessageFields([message class])) {
        if (field.repeated) {
            if (field.countGetter != NULL &&
                ((NSUInteger (*)(id, SEL))objc_msgSend)(message, field.countGetter) == 0) {
                continue;
            }
            id value = ((id (*)(id, SEL))objc_msgSend)(message, field.getter);
            YTKACEWalkArray(value, walk, depth);
            continue;
        }
        if (!((BOOL (*)(id, SEL))objc_msgSend)(message, field.hasGetter)) continue;
        if ([field.name hasPrefix:@"nextContinuation"]) {
            if (!YTKACEWalkDrops(((id (*)(id, SEL))objc_msgSend)(message, field.getter), walk)) continue;
            if (field.hasSetter != NULL) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(message, field.hasSetter, NO);
                walk->removed++;
            } else if (field.valueSetter != NULL) {
                ((void (*)(id, SEL, id))objc_msgSend)(message, field.valueSetter, nil);
                walk->removed++;
            }
            continue;
        }
        id value = ((id (*)(id, SEL))objc_msgSend)(message, field.getter);
        if ([field.name isEqualToString:@"reloadContinuationData"]) {
            YTKACENoteReloadToken(value);
            continue;
        }
        YTKACEWalkMessage(value, walk, depth + 1);
    }
    for (id extension in YTKACESetExtensions(message)) {
        if (YTKACEKVC(extension, @"msgClass") == nil) continue;
        id value = YTKACEExtensionValue(message, extension);
        if ([value isKindOfClass:NSArray.class]) {
            YTKACEWalkArray(value, walk, depth);
        } else {
            YTKACEWalkMessage(value, walk, depth + 1);
        }
    }
}

static YTKACEHomeWalk YTKACEWalk(id root, BOOL strip, BOOL homeTokensOnly, NSString *where) {
    YTKACEHomeWalk walk = {strip, homeTokensOnly, 0, 0, 0};
    if (root == nil) return walk;
    if ([root isKindOfClass:NSArray.class]) {
        YTKACEWalkArray(root, &walk, 0);
    } else {
        YTKACEWalkMessage(root, &walk, 0);
    }
    YTKACEDebugLog(@"homelimit", @"%@: %@ %lu continuation(s), owner %ld, visited %lu (%@)",
                   where, strip ? @"removed" : @"checked", (unsigned long)walk.removed,
                   (long)walk.owner, (unsigned long)walk.visited, NSStringFromClass([root class]));
    return walk;
}

#pragma mark - Counting

void YTKACEHomeFeedNoteRequest(NSString *continuation) {
    NSInteger limit = YTKACEHomePageLimit();
    if (limit <= 0) return;
    @synchronized (YTKACEHomeFeedLock()) {
        BOOL fresh = continuation.length == 0 || [YTKACEHomeReloadTokens containsObject:continuation];
        if (fresh) {
            YTKACEHomeRequestTime = [NSDate timeIntervalSinceReferenceDate];
            if (YTKACEHomePages == 1 && YTKACEHomeLastToken == nil) return;
            YTKACEHomePages = 1;
            YTKACEHomeLastToken = nil;
        } else {
            // The same request is serialized more than once; count it once.
            if ([continuation isEqualToString:YTKACEHomeLastToken]) return;
            if (YTKACEHomePages >= limit) {
                YTKACEDebugLog(@"homelimit", @"Home still asked for page %ld past the limit of %ld",
                               (long)YTKACEHomePages + 1, (long)limit);
            }
            YTKACEHomeLastToken = [continuation copy];
            YTKACEHomePages = MAX(YTKACEHomePages, 1) + 1;
        }
        YTKACEHomeRequestTime = [NSDate timeIntervalSinceReferenceDate];
        YTKACEDebugLog(@"homelimit", @"Home request: page %ld of %ld%@", (long)YTKACEHomePages,
                       (long)limit, fresh ? @" (fresh)" : @"");
    }
}

// Requests overlap: a refresh can start while the next page is still on its way.
// So once YouTube is seen marking appended pages, the pages each list was given
// decide, and the request count is no longer used.
static BOOL YTKACEHomeAppendsSeen;

// Whether a Home list that holds this many pages stops here.
static BOOL YTKACEHomeEndsAfter(NSInteger pages) {
    NSInteger limit = YTKACEHomePageLimit();
    if (limit <= 0) return NO;
    if (pages >= limit) return YES;
    @synchronized (YTKACEHomeFeedLock()) {
        return !YTKACEHomeAppendsSeen && YTKACEHomePages >= limit;
    }
}

// Home pages a section list controller was given since its last fresh load, or
// -1 once its pages turned out to belong to another feed.
static const void *YTKACEHomeListPagesKey = &YTKACEHomeListPagesKey;

static NSInteger YTKACEHomeListPages(id controller) {
    return controller == nil ? 0 : [objc_getAssociatedObject(controller, YTKACEHomeListPagesKey) integerValue];
}

static void YTKACESetHomeListPages(id controller, NSInteger pages) {
    if (controller == nil) return;
    objc_setAssociatedObject(controller, YTKACEHomeListPagesKey, @(pages), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#pragma mark - Trimming

static NSString *YTKACEControllerBrowseID(id controller);

static BOOL YTKACEIsHomeController(id controller) {
    return [YTKACEControllerBrowseID(controller) isEqualToString:YTKACEHomeBrowseID];
}

void YTKACEHomeFeedTrimResponse(id controller, id response) {
    if (response == nil || YTKACEHomePageLimit() <= 0 || !YTKACEIsHomeController(controller)) return;
    @synchronized (YTKACEHomeFeedLock()) {
        // A full Home response is always a first page, even without a request we saw.
        if (YTKACEHomePages == 0) YTKACEHomePages = 1;
    }
    YTKACEWalk(response, YTKACEHomeEndsAfter(1), NO, @"Home response");
}

// True for a short while after Home asked for a page, while its answer arrives.
static BOOL YTKACEHomeRequestRecent(void) {
    @synchronized (YTKACEHomeFeedLock()) {
        return YTKACEHomeRequestTime > 0 && [NSDate timeIntervalSinceReferenceDate] - YTKACEHomeRequestTime < 10;
    }
}

static BOOL YTKACEIsHomeSurface(NSInteger surfaceKind) {
    return surfaceKind > 0 || (surfaceKind == 0 && YTKACEHomeRequestRecent());
}

static NSString *YTKACEControllerBrowseID(id controller) {
    for (NSString *name in @[@"browseID", @"browseIdentifier"]) {
        SEL selector = NSSelectorFromString(name);
        if (![controller respondsToSelector:selector]) continue;
        id value = ((id (*)(id, SEL))objc_msgSend)(controller, selector);
        if ([value isKindOfClass:NSString.class] && [value length] != 0) return value;
    }
    return nil;
}

NSInteger YTKACEHomeAncestorKind(id controller) {
    SEL parentSel = NSSelectorFromString(@"parentViewController");
    id walk = controller;
    for (NSUInteger depth = 0; walk != nil && depth < 12; depth++) {
        NSString *browseID = YTKACEControllerBrowseID(walk);
        if (browseID != nil) return YTKACEIsHomeBrowseID(browseID) ? 1 : -1;
        id parent = [walk respondsToSelector:parentSel]
            ? ((id (*)(id, SEL))objc_msgSend)(walk, parentSel) : nil;
        if (parent == walk) break;
        walk = parent;
    }
    return 0;
}

void YTKACEHomeFeedTrimPage(id controller, id model, NSInteger surfaceKind, BOOL append) {
    const NSInteger limit = YTKACEHomePageLimit();
    if (model == nil || limit <= 0 || surfaceKind < 0) return;
    const NSInteger before = YTKACEHomeListPages(controller);
    const BOOL surface = YTKACEIsHomeSurface(surfaceKind) && !(append && before < 0);
    const NSInteger pages = append ? MAX(before, 1) + 1 : 1;
    const YTKACEHomeWalk walk = YTKACEWalk(model, YTKACEHomeEndsAfter(pages), !surface, @"Home page");
    // A list that was Home stays Home for a page without a readable token.
    const BOOL home = walk.owner > 0 || (walk.owner == 0 && (surface || (append && before > 0)));
    if (!home) {
        YTKACESetHomeListPages(controller, walk.owner < 0 || (append && before < 0) ? -1 : 0);
        return;
    }
    if (append) {
        @synchronized (YTKACEHomeFeedLock()) {
            YTKACEHomeAppendsSeen = YES;
        }
    }
    // The list already ended, but this page was on its way or was asked for by a
    // continuation that can't be seen. Show nothing of it.
    if (append && before >= limit) {
        id contents = YTKACEKVC(model, @"contentsArray");
        if ([contents isKindOfClass:NSMutableArray.class]) {
            YTKACEDebugLog(@"homelimit", @"Dropped a page past the limit (%lu sections)",
                           (unsigned long)[contents count]);
            [(NSMutableArray *)contents removeAllObjects];
        }
        return;
    }
    YTKACESetHomeListPages(controller, pages);
    YTKACEDebugLog(@"homelimit", @"Home list has page %ld of %ld", (long)pages, (long)limit);
}

NSArray *YTKACEHomeFeedTrimSections(id controller, NSArray *sections, NSInteger surfaceKind) {
    if (![sections isKindOfClass:NSArray.class] || sections.count == 0) return sections;
    const NSInteger pages = YTKACEHomeListPages(controller);
    if (surfaceKind < 0 || pages < 0 || !YTKACEHomeEndsAfter(MAX(pages, 1))) return sections;
    NSMutableArray *copy = [sections mutableCopy];
    const YTKACEHomeWalk walk = YTKACEWalk(copy, YES, !YTKACEIsHomeSurface(surfaceKind), @"Home sections");
    return walk.removed == 0 ? sections : copy;
}

void YTKACEHomeFeedTrimFirstModel(id model, NSInteger surfaceKind) {
    if (model == nil || surfaceKind < 0 || YTKACEHomePageLimit() != 1) return;
    YTKACEWalk(model, YES, !YTKACEIsHomeSurface(surfaceKind), @"Home model");
}

void YTKACEHomeFeedTrimTabs(id controller, id model) {
    if (model == nil || YTKACEHomePageLimit() <= 0) return;
    const NSInteger kind = YTKACEHomeAncestorKind(controller);
    if (kind < 0) return;
    YTKACEWalk(model, YTKACEHomeEndsAfter(1), !YTKACEIsHomeSurface(kind), @"Home tabs");
}
