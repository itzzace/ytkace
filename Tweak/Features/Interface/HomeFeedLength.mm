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

// Home can hold a Subscriptions tab under the same controller. Its next page
// names FEsubscriptions, so it stays.
static BOOL YTKACELoadsAnotherFeed(id continuation) {
    NSString *browseID = YTKACETokenBrowseID(YTKACEContinuationToken(continuation, 0));
    return browseID != nil && !YTKACEIsHomeBrowseID(browseID);
}

typedef struct {
    BOOL strip;
    NSUInteger removed;
    NSUInteger visited;
} YTKACEHomeWalk;

static void YTKACEWalkMessage(id message, YTKACEHomeWalk *walk, NSUInteger depth);

static void YTKACEWalkArray(NSArray *array, YTKACEHomeWalk *walk, NSUInteger depth) {
    if (![array isKindOfClass:NSArray.class] || array.count == 0) return;
    if (walk->strip && [array isKindOfClass:NSMutableArray.class]) {
        NSIndexSet *drop = [array indexesOfObjectsPassingTest:
            ^BOOL(id element, __unused NSUInteger index, __unused BOOL *stop) {
            return (YTKACEIsContinuationItem(element) || YTKACEIsNextOnlyContinuation(element)) &&
                !YTKACELoadsAnotherFeed(element);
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
            if (walk->strip && YTKACELoadsAnotherFeed(((id (*)(id, SEL))objc_msgSend)(message, field.getter))) continue;
            if (walk->strip && field.hasSetter != NULL) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(message, field.hasSetter, NO);
                walk->removed++;
            } else if (walk->strip && field.valueSetter != NULL) {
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

static NSUInteger YTKACEWalk(id root, BOOL strip, NSString *where) {
    if (root == nil) return 0;
    YTKACEHomeWalk walk = {strip, 0, 0};
    if ([root isKindOfClass:NSArray.class]) {
        YTKACEWalkArray(root, &walk, 0);
    } else {
        YTKACEWalkMessage(root, &walk, 0);
    }
    YTKACEDebugLog(@"homelimit", @"%@: %@ %lu continuation(s), visited %lu (%@)",
                   where, strip ? @"removed" : @"checked", (unsigned long)walk.removed,
                   (unsigned long)walk.visited, NSStringFromClass([root class]));
    return walk.removed;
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

static BOOL YTKACEHomeShouldEnd(void) {
    NSInteger limit = YTKACEHomePageLimit();
    if (limit <= 0) return NO;
    @synchronized (YTKACEHomeFeedLock()) {
        return YTKACEHomePages >= limit || (YTKACEHomePages == 0 && limit == 1);
    }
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
    YTKACEWalk(response, YTKACEHomeShouldEnd(), @"Home response");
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

void YTKACEHomeFeedTrimPage(id model, NSInteger surfaceKind) {
    if (model == nil || YTKACEHomePageLimit() <= 0 || !YTKACEIsHomeSurface(surfaceKind)) return;
    YTKACEWalk(model, YTKACEHomeShouldEnd(), @"Home page");
}

NSArray *YTKACEHomeFeedTrimSections(NSArray *sections, NSInteger surfaceKind) {
    if (![sections isKindOfClass:NSArray.class] || sections.count == 0) return sections;
    if (YTKACEHomePageLimit() <= 0 || !YTKACEIsHomeSurface(surfaceKind) || !YTKACEHomeShouldEnd()) {
        return sections;
    }
    NSMutableArray *copy = [sections mutableCopy];
    if (YTKACEWalk(copy, YES, @"Home sections") == 0) return sections;
    return copy;
}

void YTKACEHomeFeedTrimTabs(id controller, id model) {
    if (model == nil || YTKACEHomePageLimit() <= 0) return;
    if (!YTKACEIsHomeSurface(YTKACEHomeAncestorKind(controller))) return;
    YTKACEWalk(model, YTKACEHomeShouldEnd(), @"Home tabs");
}
