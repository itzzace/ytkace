#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../Downloads/DownloadLog.h"

#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <stdatomic.h>

static NSString * const YTKACEYouTubeIdentifier = @"com.google.ios.youtube";
static NSString * const YTKACEYouTubeName = @"YouTube";

static IMP OriginalBundleWithIdentifier;
static IMP OriginalBundleIdentifier;
static IMP OriginalInfoDictionary;
static IMP OriginalInfoValue;
static IMP OriginalSSOSetTemporary;
static IMP OriginalSSOConfigurationInit;
static IMP OriginalGroupContainerURL;
static IMP OriginalApplicationSetDelegate;
static IMP OriginalSetAlternateIcon, OriginalAlternateIconName, OriginalSupportsAlternateIcons;

// While iOS changes or reads the app icon it needs the real bundle id; with YouTube's
// id it asks about an app that isn't installed and gets a permission error (-54).
static atomic_int YTKACERealIdentifierDepth;

static BOOL YTKACEUseRealIdentifier(void) {
    return atomic_load(&YTKACERealIdentifierDepth) > 0;
}

static BOOL YTKACEIsSideloaded(void) {
    NSURL *receiptURL = NSBundle.mainBundle.appStoreReceiptURL;
    NSString *path = receiptURL.path;
    return path.length == 0 ||
        ![NSFileManager.defaultManager fileExistsAtPath:path];
}

static NSString *YTKACECurrentAccessGroup(void) {
    static NSString *accessGroup;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSDictionary *query = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrAccount: @"YTKACEDummyItem",
            (__bridge id)kSecAttrService: @"YTKACEDummyService",
            (__bridge id)kSecReturnAttributes: @YES
        };
        CFTypeRef result = NULL;
        OSStatus status = SecItemCopyMatching(
            (__bridge CFDictionaryRef)query,
            &result
        );
        if (status == errSecItemNotFound) {
            status = SecItemAdd((__bridge CFDictionaryRef)query, &result);
        }
        if (status == errSecDuplicateItem) {
            status = SecItemCopyMatching(
                (__bridge CFDictionaryRef)query,
                &result
            );
        }
        if (status == errSecSuccess && result != NULL) {
            NSDictionary *attributes = CFBridgingRelease(result);
            id value = attributes[(__bridge id)kSecAttrAccessGroup];
            if ([value isKindOfClass:NSString.class]) {
                accessGroup = [value copy];
            }
        } else if (result != NULL) {
            CFRelease(result);
        }
    });
    return accessGroup;
}

static NSString *YTKACEAccessGroup(id receiver, SEL selector) {
    (void)receiver;
    (void)selector;
    return YTKACECurrentAccessGroup();
}

static NSBundle *YTKACEBundleWithIdentifier(id receiver,
                                            SEL selector,
                                            NSString *identifier) {
    if ([identifier isEqualToString:YTKACEYouTubeIdentifier]) {
        return NSBundle.mainBundle;
    }
    return OriginalBundleWithIdentifier == NULL
        ? nil
        : ((id (*)(id, SEL, id))OriginalBundleWithIdentifier)(
            receiver, selector, identifier
        );
}

static NSString *YTKACEBundleIdentifier(NSBundle *receiver, SEL selector) {
    if (receiver == NSBundle.mainBundle && !YTKACEUseRealIdentifier()) {
        return YTKACEYouTubeIdentifier;
    }
    return OriginalBundleIdentifier == NULL
        ? nil
        : ((id (*)(id, SEL))OriginalBundleIdentifier)(receiver, selector);
}

static NSDictionary *YTKACEInfoDictionary(NSBundle *receiver, SEL selector) {
    NSDictionary *info = OriginalInfoDictionary == NULL
        ? nil
        : ((id (*)(id, SEL))OriginalInfoDictionary)(receiver, selector);
    if (receiver != NSBundle.mainBundle || info == nil || YTKACEUseRealIdentifier()) {
        return info;
    }
    NSMutableDictionary *updated = [info mutableCopy];
    updated[@"CFBundleIdentifier"] = YTKACEYouTubeIdentifier;
    updated[@"CFBundleDisplayName"] = YTKACEYouTubeName;
    updated[@"CFBundleName"] = YTKACEYouTubeName;
    return [updated copy];
}

static id YTKACEInfoValue(NSBundle *receiver,
                          SEL selector,
                          NSString *key) {
    if (receiver == NSBundle.mainBundle && !YTKACEUseRealIdentifier()) {
        if ([key isEqualToString:@"CFBundleIdentifier"]) {
            return YTKACEYouTubeIdentifier;
        }
        if ([key isEqualToString:@"CFBundleDisplayName"] ||
            [key isEqualToString:@"CFBundleName"]) {
            return YTKACEYouTubeName;
        }
    }
    return OriginalInfoValue == NULL
        ? nil
        : ((id (*)(id, SEL, id))OriginalInfoValue)(receiver, selector, key);
}

static BOOL YTKACETrue(id receiver, SEL selector) {
    (void)receiver;
    (void)selector;
    return YES;
}

static BOOL YTKACEFalse(id receiver, SEL selector) {
    (void)receiver;
    (void)selector;
    return NO;
}

static NSString *YTKACEAppName(id receiver, SEL selector) {
    (void)receiver;
    (void)selector;
    return YTKACEYouTubeName;
}

static NSString *YTKACEAppIdentifier(id receiver, SEL selector) {
    (void)receiver;
    (void)selector;
    return YTKACEYouTubeIdentifier;
}

static void YTKACESetTemporaryDisabled(id receiver,
                                       SEL selector,
                                       BOOL disabled) {
    (void)disabled;
    if (OriginalSSOSetTemporary != NULL) {
        ((void (*)(id, SEL, BOOL))OriginalSSOSetTemporary)(
            receiver, selector, NO
        );
    }
}

static id YTKACEConfigurationInit(id receiver,
                                  SEL selector,
                                  id clientID,
                                  id services) {
    id value = OriginalSSOConfigurationInit == NULL
        ? receiver
        : ((id (*)(id, SEL, id, id))OriginalSSOConfigurationInit)(
            receiver, selector, clientID, services
        );
    if (value != nil) {
        @try {
            [value setValue:YTKACEYouTubeName forKey:@"_shortAppName"];
            [value setValue:YTKACEYouTubeIdentifier
                     forKey:@"_applicationIdentifier"];
        } @catch (__unused NSException *exception) {
        }
    }
    return value;
}

static NSURL *YTKACEGroupContainerURL(NSFileManager *receiver,
                                      SEL selector,
                                      NSString *identifier) {
    NSURL *original = OriginalGroupContainerURL == NULL
        ? nil
        : ((id (*)(id, SEL, id))OriginalGroupContainerURL)(
            receiver, selector, identifier
        );
    if (original != nil || ![identifier containsString:@"group."]) {
        return original;
    }
    NSURL *support = [[receiver URLsForDirectory:NSApplicationSupportDirectory
                                        inDomains:NSUserDomainMask] lastObject];
    if (support == nil) {
        return nil;
    }
    NSURL *fallback = [support URLByAppendingPathComponent:@"AppGroup"
                                               isDirectory:YES];
    [receiver createDirectoryAtURL:fallback
       withIntermediateDirectories:YES
                        attributes:nil
                             error:nil];
    return fallback;
}

static BOOL YTKACEApplicationOpenURL(id receiver,
                                     SEL selector,
                                     UIApplication *application,
                                     NSURL *URL,
                                     NSDictionary *options) {
    (void)selector;
    SEL legacy = NSSelectorFromString(
        @"application:openURL:sourceApplication:annotation:"
    );
    if ([receiver respondsToSelector:legacy]) {
        id source = options[UIApplicationOpenURLOptionsSourceApplicationKey];
        id annotation = options[UIApplicationOpenURLOptionsAnnotationKey];
        return ((BOOL (*)(id, SEL, id, id, id, id))objc_msgSend)(
            receiver,
            legacy,
            application,
            URL,
            source,
            annotation
        );
    }
    SEL older = NSSelectorFromString(@"application:handleOpenURL:");
    if ([receiver respondsToSelector:older]) {
        return ((BOOL (*)(id, SEL, id, id))objc_msgSend)(
            receiver,
            older,
            application,
            URL
        );
    }
    return NO;
}

static void YTKACEApplicationSetDelegate(UIApplication *receiver,
                                         SEL selector,
                                         id delegate) {
    if (delegate != nil &&
        [NSBundle.mainBundle objectForInfoDictionaryKey:
            @"LSSupportsOpeningDocumentsInPlace"] != nil) {
        SEL openSelector = NSSelectorFromString(@"application:openURL:options:");
        Class delegateClass = object_getClass(delegate);
        if (class_getInstanceMethod(delegateClass, openSelector) == NULL) {
            class_addMethod(delegateClass,
                            openSelector,
                            (IMP)YTKACEApplicationOpenURL,
                            "B@:@@@");
        }
    }
    if (OriginalApplicationSetDelegate != NULL) {
        ((void (*)(id, SEL, id))OriginalApplicationSetDelegate)(
            receiver,
            selector,
            delegate
        );
    }
}

static void YTKACESetAlternateIcon(UIApplication *receiver, SEL selector, NSString *name, void (^completion)(NSError *)) {
    atomic_fetch_add(&YTKACERealIdentifierDepth, 1);
    // Released once: by iOS's callback or the timeout, whichever comes first.
    NSMutableArray *pending = [NSMutableArray arrayWithObject:@YES];
    void (^release)(void) = ^{
        @synchronized (pending) {
            if (pending.count == 0) return;
            [pending removeAllObjects];
        }
        atomic_fetch_sub(&YTKACERealIdentifierDepth, 1);
    };
    // In case iOS never calls back.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), release);
    ((void (*)(id, SEL, id, id))OriginalSetAlternateIcon)(receiver, selector, name, ^(NSError *error) {
        release();
        if (completion != nil) completion(error);
    });
}

static NSString *YTKACEAlternateIconName(UIApplication *receiver, SEL selector) {
    atomic_fetch_add(&YTKACERealIdentifierDepth, 1);
    NSString *name = ((id (*)(id, SEL))OriginalAlternateIconName)(receiver, selector);
    atomic_fetch_sub(&YTKACERealIdentifierDepth, 1);
    return name;
}

static BOOL YTKACESupportsAlternateIcons(UIApplication *receiver, SEL selector) {
    atomic_fetch_add(&YTKACERealIdentifierDepth, 1);
    BOOL supported = ((BOOL (*)(id, SEL))OriginalSupportsAlternateIcons)(receiver, selector);
    atomic_fetch_sub(&YTKACERealIdentifierDepth, 1);
    return supported;
}

// The IPA's CFBundleShortVersionString also carries the YTKACE version, so that
// sideloading apps see each release as an update (Tools/sanitize_plist.py). Put
// YouTube's own version back before YouTube's sign-in and ad code reads it.
// Changing the dictionary itself also covers code that reads it through CFBundle,
// which the NSBundle hooks below don't see.
static void YTKACERestoreYouTubeVersion(void) {
    NSString *key = @"CFBundleShortVersionString";
    id info = (__bridge id)CFBundleGetInfoDictionary(CFBundleGetMainBundle());
    NSString *version = info[@"CFBundleVersion"];
    if (version.length == 0 || [version isEqualToString:info[key]]) return;
    if ([info respondsToSelector:@selector(setObject:forKey:)]) {
        @try {
            [info setObject:version forKey:key];
        } @catch (__unused NSException *exception) {
        }
    }
    YTKACEDownloadLog(@"sideload", @"YouTube version %@ restored=%d", version,
                      [[NSBundle.mainBundle objectForInfoDictionaryKey:key] isEqual:version]);
}

void YTKACEInstallSideloadCompatibilityHooks(void) {
    if (!YTKACEIsSideloaded()) {
        return;
    }
    YTKACERestoreYouTubeVersion();
    YTKACECurrentAccessGroup();

    YTKACEInstallInstanceHook(@"UIApplication", @"setDelegate:",
                              (IMP)YTKACEApplicationSetDelegate,
                              &OriginalApplicationSetDelegate);

    NSString *realIdentifier = NSBundle.mainBundle.bundleIdentifier;
    if (![realIdentifier isEqualToString:YTKACEYouTubeIdentifier]) {
        YTKACEInstallClassHook(@"NSBundle", @"bundleWithIdentifier:",
                               (IMP)YTKACEBundleWithIdentifier,
                               &OriginalBundleWithIdentifier);
        YTKACEInstallInstanceHook(@"NSBundle", @"bundleIdentifier",
                                  (IMP)YTKACEBundleIdentifier,
                                  &OriginalBundleIdentifier);
        YTKACEInstallInstanceHook(@"NSBundle", @"infoDictionary",
                                  (IMP)YTKACEInfoDictionary,
                                  &OriginalInfoDictionary);
        YTKACEInstallInstanceHook(@"NSBundle", @"objectForInfoDictionaryKey:",
                                  (IMP)YTKACEInfoValue,
                                  &OriginalInfoValue);
        YTKACEInstallInstanceHook(@"UIApplication", @"setAlternateIconName:completionHandler:",
                                  (IMP)YTKACESetAlternateIcon, &OriginalSetAlternateIcon);
        YTKACEInstallInstanceHook(@"UIApplication", @"alternateIconName",
                                  (IMP)YTKACEAlternateIconName, &OriginalAlternateIconName);
        YTKACEInstallInstanceHook(@"UIApplication", @"supportsAlternateIcons",
                                  (IMP)YTKACESupportsAlternateIcons, &OriginalSupportsAlternateIcons);
    }

    YTKACEInstallClassHook(@"YTVersionUtils", @"appName",
                           (IMP)YTKACEAppName, NULL);
    YTKACEInstallClassHook(@"YTVersionUtils", @"appID",
                           (IMP)YTKACEAppIdentifier, NULL);
    YTKACEInstallInstanceHook(@"SSOConfiguration", @"shouldEnableSafariSignIn",
                              (IMP)YTKACETrue, NULL);
    YTKACEInstallInstanceHook(@"SSOConfiguration", @"temporarilyDisableSafariSignIn",
                              (IMP)YTKACEFalse, NULL);
    YTKACEInstallInstanceHook(@"SSOConfiguration", @"setTemporarilyDisableSafariSignIn:",
                              (IMP)YTKACESetTemporaryDisabled,
                              &OriginalSSOSetTemporary);
    YTKACEInstallInstanceHook(@"SSOConfiguration",
                              @"initWithClientID:supportedAccountServices:",
                              (IMP)YTKACEConfigurationInit,
                              &OriginalSSOConfigurationInit);

    YTKACEInstallClassHook(@"SSOKeychainHelper", @"accessGroup",
                           (IMP)YTKACEAccessGroup, NULL);
    YTKACEInstallClassHook(@"SSOKeychainHelper", @"sharedAccessGroup",
                           (IMP)YTKACEAccessGroup, NULL);
    YTKACEInstallClassHook(@"SSOKeychainCore", @"accessGroup",
                           (IMP)YTKACEAccessGroup, NULL);
    YTKACEInstallClassHook(@"SSOKeychainCore", @"sharedAccessGroup",
                           (IMP)YTKACEAccessGroup, NULL);
    YTKACEInstallInstanceHook(@"UICKeyChainStore", @"accessGroup",
                              (IMP)YTKACEAccessGroup, NULL);

    YTKACEInstallInstanceHook(@"NSFileManager",
                              @"containerURLForSecurityApplicationGroupIdentifier:",
                              (IMP)YTKACEGroupContainerURL,
                              &OriginalGroupContainerURL);
    YTKACEInstallClassHook(@"GULAppEnvironmentUtil", @"isFromAppStore",
                           (IMP)YTKACETrue, NULL);
    YTKACEInstallClassHook(@"APMAEU", @"isFAS",
                           (IMP)YTKACETrue, NULL);
    YTKACEInstallClassHook(@"SSOClientLogin", @"defaultSourceString",
                           (IMP)YTKACEAppIdentifier, NULL);
}
