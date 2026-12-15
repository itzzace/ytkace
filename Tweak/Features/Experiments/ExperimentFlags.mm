#import "ExperimentFlags.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"

#import <dlfcn.h>
#import <objc/runtime.h>
#import <objc/message.h>

// Our own take on YTABConfig: YouTube reads its A/B tests through BOOL getters
// on three config objects. A flag the user changed gets a getter that returns
// their value; everything else is left alone. Flags YTKACE already hooks are
// locked so an override can't undo a YTKACE feature.

static NSString *const YTKACEExperimentOverridesKey = @"YTKACE.Preference.Experiments.Overrides";
static NSString *const YTKACEExperimentPausedKey = @"YTKACE.Experiments.Paused";
static NSString *const YTKACEExperimentPendingKey = @"YTKACE.Experiments.PendingLaunches";

static NSArray<NSString *> *YTKACEExperimentClasses(void) {
    return @[@"YTColdConfig", @"YTHotConfig", @"YTGlobalConfig"];
}

// Getters YouTube had before an override replaced them, keyed like the flags.
static NSMutableDictionary<NSString *, NSValue *> *YTKACEExperimentOriginals;

// The live config objects, caught as YouTube makes them, to read its values.
static __weak id YTKACEExperimentInstances[3];
static IMP YTKACEExperimentAllocOriginals[3];

#define YTKACE_CONFIG_ALLOC(index) \
    static id YTKACEConfigAlloc##index(id cls, SEL selector, struct _NSZone *zone) { \
        id object = ((id (*)(id, SEL, struct _NSZone *))YTKACEExperimentAllocOriginals[index])(cls, selector, zone); \
        if (object != nil && [cls isEqual:NSClassFromString(YTKACEExperimentClasses()[index])]) { \
            YTKACEExperimentInstances[index] = object; \
        } \
        return object; \
    }
YTKACE_CONFIG_ALLOC(0)
YTKACE_CONFIG_ALLOC(1)
YTKACE_CONFIG_ALLOC(2)

static BOOL YTKACEIsOwnCode(IMP imp) {
    static const void *ownBase;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Dl_info info;
        if (dladdr((const void *)&YTKACEInstallExperimentHooks, &info) != 0) ownBase = info.dli_fbase;
    });
    Dl_info info;
    return imp != NULL && ownBase != NULL && dladdr((const void *)imp, &info) != 0 && info.dli_fbase == ownBase;
}

static BOOL YTKACEIsFlagMethod(Method method) {
    if (method_getNumberOfArguments(method) != 2) return NO;
    char type[8] = {0};
    method_getReturnType(method, type, sizeof(type));
    return type[0] == 'B' || type[0] == 'c';
}

static NSString *YTKACEExperimentKey(NSString *className, NSString *name) {
    return [NSString stringWithFormat:@"%@.%@", className, name];
}

static BOOL YTKACESplitKey(NSString *key, Class *cls, SEL *selector, NSUInteger *index) {
    NSRange dot = [key rangeOfString:@"."];
    if (dot.location == NSNotFound) return NO;
    NSString *className = [key substringToIndex:dot.location];
    NSUInteger position = [YTKACEExperimentClasses() indexOfObject:className];
    Class found = NSClassFromString(className);
    if (position == NSNotFound || found == Nil) return NO;
    if (cls) *cls = found;
    if (selector) *selector = NSSelectorFromString([key substringFromIndex:dot.location + 1]);
    if (index) *index = position;
    return YES;
}

NSDictionary<NSString *, NSNumber *> *YTKACEExperimentOverrides(void) {
    id stored = YTKACEPreferenceObject(YTKACEExperimentOverridesKey);
    return [stored isKindOfClass:NSDictionary.class] ? stored : @{};
}

void YTKACESetExperimentOverride(NSString *key, NSNumber *value) {
    if (key.length == 0) return;
    NSMutableDictionary *overrides = [YTKACEExperimentOverrides() mutableCopy];
    overrides[key] = value != nil ? @(value.boolValue) : nil;
    YTKACESetPreferenceObject(YTKACEExperimentOverridesKey, overrides.count ? overrides : nil);
}

void YTKACEResetExperimentOverrides(void) {
    YTKACESetPreferenceObject(YTKACEExperimentOverridesKey, nil);
}

BOOL YTKACEExperimentsPaused(void) {
    return [NSUserDefaults.standardUserDefaults boolForKey:YTKACEExperimentPausedKey];
}

void YTKACEResumeExperiments(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults removeObjectForKey:YTKACEExperimentPausedKey];
    [defaults removeObjectForKey:YTKACEExperimentPendingKey];
}

NSArray<NSDictionary *> *YTKACEExperimentFlags(void) {
    static NSArray *cached;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableArray *flags = [NSMutableArray array];
        NSArray *sources = @[@"Cold", @"Hot", @"Global"];
        [YTKACEExperimentClasses() enumerateObjectsUsingBlock:^(NSString *className, NSUInteger index, BOOL *stop) {
            (void)stop;
            Class top = NSClassFromString(className);
            NSMutableSet *seen = [NSMutableSet set];
            for (Class cls = top; cls != Nil && cls != NSObject.class; cls = class_getSuperclass(cls)) {
                unsigned int count = 0;
                Method *methods = class_copyMethodList(cls, &count);
                for (unsigned int i = 0; i < count; i++) {
                    if (!YTKACEIsFlagMethod(methods[i])) continue;
                    NSString *name = NSStringFromSelector(method_getName(methods[i]));
                    if ([name hasPrefix:@"_"] || [name hasPrefix:@"."] || [seen containsObject:name]) continue;
                    [seen addObject:name];
                    [flags addObject:@{@"key": YTKACEExperimentKey(className, name), @"name": name,
                                       @"source": sources[index]}];
                }
                free(methods);
            }
        }];
        [flags sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"name"] caseInsensitiveCompare:b[@"name"]];
        }];
        cached = [flags copy];
    });
    // Locked is worked out each time: YTKACE installs some hooks late.
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:cached.count];
    for (NSDictionary *flag in cached) {
        Class cls = Nil;
        SEL selector = NULL;
        YTKACESplitKey(flag[@"key"], &cls, &selector, NULL);
        BOOL overridden = YTKACEExperimentOriginals[flag[@"key"]] != nil;
        BOOL locked = !overridden && YTKACEIsOwnCode(class_getMethodImplementation(cls, selector));
        NSMutableDictionary *entry = [flag mutableCopy];
        entry[@"locked"] = @(locked);
        [result addObject:entry];
    }
    return result;
}

NSNumber *YTKACEExperimentYouTubeValue(NSString *key) {
    Class cls = Nil;
    SEL selector = NULL;
    NSUInteger index = 0;
    if (!YTKACESplitKey(key, &cls, &selector, &index)) return nil;
    id instance = YTKACEExperimentInstances[index];
    if (instance == nil) return nil;
    IMP imp = (IMP)YTKACEExperimentOriginals[key].pointerValue ?: class_getMethodImplementation(cls, selector);
    if (imp == NULL) return nil;
    @try {
        return @(((BOOL (*)(id, SEL))imp)(instance, selector));
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static void YTKACEInstallOverride(NSString *key, BOOL value) {
    Class cls = Nil;
    SEL selector = NULL;
    if (!YTKACESplitKey(key, &cls, &selector, NULL)) return;
    Method method = class_getInstanceMethod(cls, selector);
    if (method == NULL || !YTKACEIsFlagMethod(method)) return;
    // YTKACE already uses this flag; leave it to that feature.
    if (YTKACEIsOwnCode(method_getImplementation(method))) {
        YTKACEDownloadLog(@"experiments", @"skipped %@: used by YTKACE", key);
        return;
    }
    char type[8] = {0};
    method_getReturnType(method, type, sizeof(type));
    IMP replacement = type[0] == 'B'
        ? imp_implementationWithBlock(^BOOL(__unused id receiver) { return value; })
        : imp_implementationWithBlock(^signed char(__unused id receiver) { return value ? 1 : 0; });
    IMP original = NULL;
    if (YTKACEInstallInstanceHook(NSStringFromClass(cls), NSStringFromSelector(selector), replacement, &original) &&
        original != NULL) {
        YTKACEExperimentOriginals[key] = [NSValue valueWithPointer:(const void *)original];
    }
}

void YTKACEInstallExperimentHooks(void) {
    YTKACEExperimentOriginals = [NSMutableDictionary dictionary];
    IMP allocs[3] = {(IMP)YTKACEConfigAlloc0, (IMP)YTKACEConfigAlloc1, (IMP)YTKACEConfigAlloc2};
    NSArray<NSString *> *classes = YTKACEExperimentClasses();
    for (NSUInteger index = 0; index < classes.count; index++) {
        YTKACEInstallClassHook(classes[index], @"allocWithZone:", allocs[index], &YTKACEExperimentAllocOriginals[index]);
    }

    NSDictionary *overrides = YTKACEExperimentOverrides();
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (overrides.count == 0) {
        [defaults removeObjectForKey:YTKACEExperimentPendingKey];
        return;
    }
    if (YTKACEExperimentsPaused()) {
        YTKACEDownloadLog(@"experiments", @"paused, %lu overrides not applied", (unsigned long)overrides.count);
        return;
    }
    // Two launches in a row that never got going: an override may be the
    // cause, so they stay off until the user turns them back on.
    NSInteger pending = [defaults integerForKey:YTKACEExperimentPendingKey];
    if (pending >= 2) {
        [defaults setBool:YES forKey:YTKACEExperimentPausedKey];
        [defaults removeObjectForKey:YTKACEExperimentPendingKey];
        YTKACEDownloadLog(@"experiments", @"paused after %ld failed launches", (long)pending);
        return;
    }
    [defaults setInteger:pending + 1 forKey:YTKACEExperimentPendingKey];
    [overrides enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSNumber *value, BOOL *stop) {
        (void)stop;
        if ([key isKindOfClass:NSString.class] && [value respondsToSelector:@selector(boolValue)]) {
            YTKACEInstallOverride(key, value.boolValue);
        }
    }];
    YTKACEDownloadLog(@"experiments", @"applied %lu of %lu overrides",
                      (unsigned long)YTKACEExperimentOriginals.count, (unsigned long)overrides.count);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [NSUserDefaults.standardUserDefaults removeObjectForKey:YTKACEExperimentPendingKey];
    });
}
