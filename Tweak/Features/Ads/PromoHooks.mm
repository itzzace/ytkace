#import "../../YTKACE.h"
#import "../Downloads/DownloadLog.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../../UI/OverlayButtonLayout.h"

#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>

static IMP OriginalMealbarPromo;
static IMP OriginalPromosheet;
static IMP OriginalUpgradeDialog;
static IMP OriginalOldUpgradeDialog;
static IMP OriginalShouldShowUpgrade;
static IMP OriginalShouldShowUpgradeDialog;
static IMP OriginalYouTherePrompt;
static IMP OriginalThrottleInterstitial;

static BOOL YTKACEHidePromos(void) {
    return YTKACEFeatureEnabled(@"YTKACE.Preference.Ads.PremiumPromosHidden");
}

static void YTKACEMealbarPromo(id receiver, SEL selector, id event) {
    if (!YTKACEHidePromos() && OriginalMealbarPromo != NULL) {
        ((void (*)(id, SEL, id))OriginalMealbarPromo)(receiver, selector, event);
    }
}

static void YTKACEPromosheet(id receiver, SEL selector, id event) {
    if (!YTKACEHidePromos() && OriginalPromosheet != NULL) {
        ((void (*)(id, SEL, id))OriginalPromosheet)(receiver, selector, event);
    }
}

static void YTKACEUpgradeDialog(id receiver, SEL selector) {
    if (!YTKACEHidePromos() && OriginalUpgradeDialog != NULL) {
        ((void (*)(id, SEL))OriginalUpgradeDialog)(receiver, selector);
    }
}

static void YTKACEOldUpgradeDialog(id receiver, SEL selector) {
    if (!YTKACEHidePromos() && OriginalOldUpgradeDialog != NULL) {
        ((void (*)(id, SEL))OriginalOldUpgradeDialog)(receiver, selector);
    }
}

static BOOL YTKACEShouldShowUpgrade(id receiver, SEL selector) {
    return YTKACEHidePromos() ? NO :
        (OriginalShouldShowUpgrade != NULL &&
         ((BOOL (*)(id, SEL))OriginalShouldShowUpgrade)(receiver, selector));
}

static BOOL YTKACEShouldShowUpgradeDialog(id receiver, SEL selector) {
    return YTKACEHidePromos() ? NO :
        (OriginalShouldShowUpgradeDialog != NULL &&
         ((BOOL (*)(id, SEL))OriginalShouldShowUpgradeDialog)(receiver, selector));
}

// "Video paused. Continue watching?" YouTube can ask through the controller
// or a command from the server, so block every path.
static BOOL YTKACEBlockYouThere(void) {
    return YTKACEHidePromos() || YTKACEFeatureEnabled(@"YTKACE.Preference.Playback.YouThereDisabled");
}

static IMP OriginalShowYouThere;
static IMP OriginalLegacyShouldShowYouThere;
static IMP OriginalLegacyShowYouThere;
static IMP OriginalYouThereCommands;

static BOOL YTKACEShouldShowYouThere(id receiver, SEL selector) {
    return YTKACEBlockYouThere() ? NO :
        (OriginalYouTherePrompt != NULL &&
         ((BOOL (*)(id, SEL))OriginalYouTherePrompt)(receiver, selector));
}

static void YTKACEShowYouThere(id receiver, SEL selector) {
    if (YTKACEBlockYouThere()) {
        YTKACEDebugLog(@"youthere", @"blocked prompt");
        return;
    }
    if (OriginalShowYouThere != NULL) ((void (*)(id, SEL))OriginalShowYouThere)(receiver, selector);
}

static BOOL YTKACELegacyShouldShowYouThere(id receiver, SEL selector) {
    return YTKACEBlockYouThere() ? NO :
        (OriginalLegacyShouldShowYouThere != NULL &&
         ((BOOL (*)(id, SEL))OriginalLegacyShouldShowYouThere)(receiver, selector));
}

static void YTKACELegacyShowYouThere(id receiver, SEL selector) {
    if (YTKACEBlockYouThere()) return;
    if (OriginalLegacyShowYouThere != NULL) ((void (*)(id, SEL))OriginalLegacyShowYouThere)(receiver, selector);
}

static BOOL YTKACEYouThereCommands(id receiver, SEL selector) {
    return YTKACEBlockYouThere() ? NO :
        (OriginalYouThereCommands != NULL &&
         ((BOOL (*)(id, SEL))OriginalYouThereCommands)(receiver, selector));
}

static BOOL YTKACEInterstitialIsPromo(id command, NSString **outMatch) {
    if (command == nil) return NO;
    NSString *text = [[command description] lowercaseString];
    if (text.length == 0) return NO;
    if ([text containsString:@"post"] || [text containsString:@"image"] ||
        [text containsString:@"lightbox"] || [text containsString:@"attachment"]) {
        if (outMatch != NULL) *outMatch = @"post content";
        return NO;
    }
    for (NSString *marker in @[@"premium", @"upsell", @"mealbar",
                               @"promo_sheet", @"promosheet"]) {
        if ([text containsString:marker]) {
            if (outMatch != NULL) *outMatch = marker;
            return YES;
        }
    }
    return NO;
}

static BOOL YTKACEShouldThrottleInterstitial(id receiver, SEL selector) {
    if (YTKACEHidePromos()) {
        NSString *match = nil;
        BOOL promo = YTKACEInterstitialIsPromo(receiver, &match);
        if (promo) {
            YTKACEDebugLog(@"promo", @"throttled interstitial (%@)", match);
            return YES;
        }
        // Modals with client throttling rules only show
        // once per time window.
        SEL hasRules = NSSelectorFromString(@"hasModalClientThrottlingRules");
        SEL rules = NSSelectorFromString(@"modalClientThrottlingRules");
        SEL setOnce = NSSelectorFromString(@"setOncePerTimeWindow:");
        if ([receiver respondsToSelector:hasRules] && [receiver respondsToSelector:rules] &&
            ((BOOL (*)(id, SEL))objc_msgSend)(receiver, hasRules)) {
            id value = ((id (*)(id, SEL))objc_msgSend)(receiver, rules);
            if ([value respondsToSelector:setOnce]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(value, setOnce, YES);
                YTKACEDebugLog(@"promo", @"interstitial set once per window");
            }
        }
    }
    return OriginalThrottleInterstitial != NULL &&
        ((BOOL (*)(id, SEL))OriginalThrottleInterstitial)(receiver, selector);
}

// Event handlers for commerce alerts (like "renew Premium"), promo
// interstitials and promo sheets. YouTube registers them once at setup, so
// the setting applies from the next launch.
static IMP OriginalCommerceHandlers;
static IMP OriginalInterstitialHandlers;
static IMP OriginalPromosheetHandlers;

static void YTKACECommerceHandlers(id receiver, SEL selector) {
    if (YTKACEHidePromos()) {
        YTKACEDebugLog(@"promo", @"blocked commerce handlers");
        return;
    }
    if (OriginalCommerceHandlers != NULL) ((void (*)(id, SEL))OriginalCommerceHandlers)(receiver, selector);
}

static void YTKACEInterstitialHandlers(id receiver, SEL selector) {
    if (YTKACEHidePromos()) {
        YTKACEDebugLog(@"promo", @"blocked interstitial handlers");
        return;
    }
    if (OriginalInterstitialHandlers != NULL) ((void (*)(id, SEL))OriginalInterstitialHandlers)(receiver, selector);
}

static void YTKACEPromosheetHandlers(id receiver, SEL selector) {
    if (YTKACEHidePromos()) {
        YTKACEDebugLog(@"promo", @"blocked promo sheet handlers");
        return;
    }
    if (OriginalPromosheetHandlers != NULL) ((void (*)(id, SEL))OriginalPromosheetHandlers)(receiver, selector);
}

static IMP OriginalCanShowPromo[2];
static IMP OriginalCanShowPromoCap[2];
static IMP OriginalCanShowPromoCaps[2];

static BOOL YTKACECanShowPromo0(id r, SEL s) {
    if (YTKACEHidePromos()) return NO;
    return OriginalCanShowPromo[0] != NULL && ((BOOL (*)(id, SEL))OriginalCanShowPromo[0])(r, s);
}
static BOOL YTKACECanShowPromo1(id r, SEL s) {
    if (YTKACEHidePromos()) return NO;
    return OriginalCanShowPromo[1] != NULL && ((BOOL (*)(id, SEL))OriginalCanShowPromo[1])(r, s);
}
static BOOL YTKACECanShowPromoCap0(id r, SEL s, id cap) {
    if (YTKACEHidePromos()) return NO;
    return OriginalCanShowPromoCap[0] != NULL && ((BOOL (*)(id, SEL, id))OriginalCanShowPromoCap[0])(r, s, cap);
}
static BOOL YTKACECanShowPromoCap1(id r, SEL s, id cap) {
    if (YTKACEHidePromos()) return NO;
    return OriginalCanShowPromoCap[1] != NULL && ((BOOL (*)(id, SEL, id))OriginalCanShowPromoCap[1])(r, s, cap);
}
static BOOL YTKACECanShowPromoCaps0(id r, SEL s, id caps) {
    if (YTKACEHidePromos()) return NO;
    return OriginalCanShowPromoCaps[0] != NULL && ((BOOL (*)(id, SEL, id))OriginalCanShowPromoCaps[0])(r, s, caps);
}
static BOOL YTKACECanShowPromoCaps1(id r, SEL s, id caps) {
    if (YTKACEHidePromos()) return NO;
    return OriginalCanShowPromoCaps[1] != NULL && ((BOOL (*)(id, SEL, id))OriginalCanShowPromoCaps[1])(r, s, caps);
}

static IMP OriginalShowSurvey;

static void YTKACEShowSurvey(id receiver, SEL selector, id renderer, id responder) {
    if (YTKACEHidePromos()) return;
    if (OriginalShowSurvey != NULL) ((void (*)(id, SEL, id, id))OriginalShowSurvey)(receiver, selector, renderer, responder);
}

// Mealbars YouTube shows straight from the player response (like "Jump ahead with
// YouTube Premium"). These skip YTMealbarPromoController.
static IMP OriginalWatchFirstMealbar, OriginalWatchElementsMealbar, OriginalWatchMealbarAfterAd;

static void YTKACEWatchFirstMealbar(id receiver, SEL selector, id response, int condition) {
    if (YTKACEHidePromos() || OriginalWatchFirstMealbar == NULL) return;
    ((void (*)(id, SEL, id, int))OriginalWatchFirstMealbar)(receiver, selector, response, condition);
}

static void YTKACEWatchElementsMealbar(id receiver, SEL selector, id response, int condition) {
    if (YTKACEHidePromos() || OriginalWatchElementsMealbar == NULL) return;
    ((void (*)(id, SEL, id, int))OriginalWatchElementsMealbar)(receiver, selector, response, condition);
}

static void YTKACEWatchMealbarAfterAd(id receiver, SEL selector) {
    if (YTKACEHidePromos() || OriginalWatchMealbarAfterAd == NULL) return;
    ((void (*)(id, SEL))OriginalWatchMealbarAfterAd)(receiver, selector);
}

// "Get Premium" next to "View channel" on the You page. The header is an Elements
// template that carries its buttons as a list inside its data; the entry whose tap opens
// the Premium page (browse id SPunlimited) is cut out and the lengths above it rewritten.
static IMP OriginalPageHeaderContent;  // YTIElementRenderer elementData
static const void *YTKACEPageHeaderCleanKey = &YTKACEPageHeaderCleanKey;

static BOOL YTKACEPBVarint(const uint8_t *bytes, NSUInteger length, NSUInteger *offset, uint64_t *value) {
    uint64_t result = 0;
    for (NSUInteger shift = 0; shift < 64 && *offset < length; shift += 7) {
        uint8_t byte = bytes[(*offset)++];
        result |= (uint64_t)(byte & 0x7f) << shift;
        if ((byte & 0x80) == 0) { *value = result; return YES; }
    }
    return NO;
}

static void YTKACEPBAppendVarint(NSMutableData *out, uint64_t value) {
    do {
        uint8_t byte = value & 0x7f;
        value >>= 7;
        if (value) byte |= 0x80;
        [out appendBytes:&byte length:1];
    } while (value);
}

typedef struct { uint64_t key; NSRange whole; NSRange payload; BOOL delimited; } YTKACEPBField;

// Splits bytes into top-level fields; NO if they aren't a valid message.
static BOOL YTKACEPBFields(NSData *data, NSMutableData *fields) {
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger length = data.length, offset = 0;
    while (offset < length) {
        NSUInteger start = offset;
        uint64_t key = 0, value = 0;
        if (!YTKACEPBVarint(bytes, length, &offset, &key) || (key >> 3) == 0) return NO;
        YTKACEPBField field = {key, {0, 0}, {0, 0}, NO};
        switch (key & 7) {
            case 0: if (!YTKACEPBVarint(bytes, length, &offset, &value)) return NO; break;
            case 1: if (offset + 8 > length) return NO; offset += 8; break;
            case 5: if (offset + 4 > length) return NO; offset += 4; break;
            case 2:
                if (!YTKACEPBVarint(bytes, length, &offset, &value) || value > length - offset) return NO;
                field.payload = NSMakeRange(offset, (NSUInteger)value);
                field.delimited = YES;
                offset += (NSUInteger)value;
                break;
            default: return NO;
        }
        field.whole = NSMakeRange(start, offset - start);
        [fields appendBytes:&field length:sizeof(field)];
    }
    return YES;
}

static BOOL YTKACEPBContains(NSData *data, NSRange range, NSData *needle) {
    return [data rangeOfData:needle options:0 range:range].location != NSNotFound;
}

// Returns new bytes with the Premium list entry removed, or nil if nothing changed.
static NSData *YTKACEPBDropPremium(NSData *data, NSData *needle, NSUInteger depth) {
    if (depth > 40) return nil;
    NSMutableData *table = [NSMutableData data];
    if (!YTKACEPBFields(data, table)) return nil;
    const YTKACEPBField *fields = (const YTKACEPBField *)table.bytes;
    NSUInteger count = table.length / sizeof(YTKACEPBField);
    NSMutableData *out = nil;
    for (NSUInteger index = 0; index < count; index++) {
        YTKACEPBField field = fields[index];
        NSData *replacement = nil;
        BOOL drop = NO;
        if (field.delimited && YTKACEPBContains(data, field.payload, needle)) {
            // An entry of a list whose other entries don't open the Premium page.
            NSUInteger siblings = 0, premium = 0;
            for (NSUInteger other = 0; other < count; other++) {
                if (fields[other].key != field.key || !fields[other].delimited) continue;
                siblings++;
                if (YTKACEPBContains(data, fields[other].payload, needle)) premium++;
            }
            if (siblings >= 2 && premium < siblings) {
                drop = YES;
            } else {
                replacement = YTKACEPBDropPremium([data subdataWithRange:field.payload], needle, depth + 1);
            }
        }
        if (!drop && replacement == nil) {
            if (out != nil) [out appendData:[data subdataWithRange:field.whole]];
            continue;
        }
        if (out == nil) out = [[data subdataWithRange:NSMakeRange(0, field.whole.location)] mutableCopy];
        if (drop) continue;
        YTKACEPBAppendVarint(out, field.key);
        YTKACEPBAppendVarint(out, replacement.length);
        [out appendData:replacement];
    }
    return out;
}

// Elements read their template through elementData, so the trimmed bytes go there and
// YouTube's own objects stay as they are.
static NSData *YTKACEMenuRowRenamed(id receiver, NSData *data);
static NSData *YTKACEPremiumTrimmed(id receiver, NSData *data);

static id YTKACEElementData(id receiver, SEL selector) {
    NSData *data = OriginalPageHeaderContent != NULL ? ((id (*)(id, SEL))OriginalPageHeaderContent)(receiver, selector) : nil;
    return YTKACEMenuRowRenamed(receiver, YTKACEPremiumTrimmed(receiver, data));
}

static NSData *YTKACEPremiumTrimmed(id receiver, NSData *data) {
    if (!YTKACEHidePromos() || ![data isKindOfClass:NSData.class] || data.length == 0) return data;
    id cached = objc_getAssociatedObject(receiver, YTKACEPageHeaderCleanKey);
    if (cached != nil) return cached == (id)kCFNull ? data : cached;
    static NSData *needle, *header;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        needle = [@"SPunlimited" dataUsingEncoding:NSASCIIStringEncoding];
        header = [@"page_header.eml" dataUsingEncoding:NSASCIIStringEncoding];
    });
    NSData *trimmed = nil;
    NSRange all = NSMakeRange(0, data.length);
    if ([data rangeOfData:header options:0 range:all].location != NSNotFound &&
        [data rangeOfData:needle options:0 range:all].location != NSNotFound) {
        trimmed = YTKACEPBDropPremium(data, needle, 0);
        YTKACEDebugLog(@"promo", @"page header: removed Premium button (%lu -> %lu bytes)",
                       (unsigned long)data.length, (unsigned long)trimmed.length);
    }
    objc_setAssociatedObject(receiver, YTKACEPageHeaderCleanKey, trimmed ?: (id)kCFNull, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return trimmed ?: data;
}

// YouTube's own ⋯ rows (Report, Remix, Thanks) are Elements rows whose label is the
// field right after the row's icon name. A custom name from the button editor replaces it.
static NSData *YTKACEPBRenameAfterIcon(NSData *data, NSData *icon, NSData *label, NSUInteger depth) {
    if (depth > 40) return nil;
    NSMutableData *table = [NSMutableData data];
    if (!YTKACEPBFields(data, table)) return nil;
    const YTKACEPBField *fields = (const YTKACEPBField *)table.bytes;
    NSUInteger count = table.length / sizeof(YTKACEPBField);
    for (NSUInteger index = 0; index < count; index++) {
        YTKACEPBField field = fields[index];
        if (!field.delimited || !YTKACEPBContains(data, field.payload, icon)) continue;
        NSRange target = {NSNotFound, 0};
        NSData *replacement = nil;
        // the icon name itself, followed by a short text field: that's the label
        NSData *payload = [data subdataWithRange:field.payload];
        if (field.payload.length < 120 && [payload rangeOfData:icon options:NSDataSearchAnchored | NSDataSearchBackwards
                                                         range:NSMakeRange(0, payload.length)].location != NSNotFound) {
            if (index + 1 < count && fields[index + 1].delimited && fields[index + 1].key == 0x1a &&
                fields[index + 1].payload.length != 0 && fields[index + 1].payload.length < 80) {
                target = fields[index + 1].whole;
                replacement = label;
            }
        } else {
            replacement = YTKACEPBRenameAfterIcon(payload, icon, label, depth + 1);
            if (replacement != nil) target = field.whole;
        }
        if (replacement == nil) continue;
        NSMutableData *out = [[data subdataWithRange:NSMakeRange(0, target.location)] mutableCopy];
        YTKACEPBAppendVarint(out, target.location == field.whole.location ? field.key : 0x1a);
        YTKACEPBAppendVarint(out, replacement.length);
        [out appendData:replacement];
        [out appendData:[data subdataWithRange:NSMakeRange(NSMaxRange(target), data.length - NSMaxRange(target))]];
        return out;
    }
    return nil;
}

static const void *YTKACEMenuRowNameKey = &YTKACEMenuRowNameKey;

static NSData *YTKACEMenuRowRenamed(id receiver, NSData *data) {
    if (![data isKindOfClass:NSData.class] || data.length == 0) return data;
    NSDictionary *names = [NSUserDefaults.standardUserDefaults dictionaryForKey:YTKACEOverlayNamesKey];
    if (names.count == 0) return data;
    static NSData *marker;
    static NSDictionary<NSString *, NSData *> *icons;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        marker = [@"overflow_menu" dataUsingEncoding:NSASCIIStringEncoding];
        icons = @{@"yt.menu.Report": [@"/flag_24pt" dataUsingEncoding:NSASCIIStringEncoding],
                  @"yt.menu.Remix": [@"/remix_24pt" dataUsingEncoding:NSASCIIStringEncoding],
                  @"yt.menu.Thanks": [@"/dollar_sign_heart_24pt" dataUsingEncoding:NSASCIIStringEncoding]};
    });
    NSRange head = NSMakeRange(0, MIN(data.length, (NSUInteger)80));
    if ([data rangeOfData:marker options:0 range:head].location == NSNotFound) return data;
    NSArray *cached = objc_getAssociatedObject(receiver, YTKACEMenuRowNameKey);
    if (cached.count == 3 && cached[0] == data && [cached[1] isEqual:names]) return cached[2];
    NSData *result = data;
    for (NSString *identifier in icons) {
        NSString *name = names[identifier];
        if (![name isKindOfClass:NSString.class] || name.length == 0) continue;
        NSData *renamed = YTKACEPBRenameAfterIcon(result, icons[identifier], [name dataUsingEncoding:NSUTF8StringEncoding], 0);
        if (renamed != nil) {
            YTKACEDebugLog(@"menurename", @"%@ row renamed to %@", identifier, name);
            result = renamed;
            break;
        }
    }
    objc_setAssociatedObject(receiver, YTKACEMenuRowNameKey, @[data, names, result], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return result;
}

void YTKACEInstallPromoHooks(void) {
    YTKACEInstallInstanceHook(@"YTIElementRenderer", @"elementData",
                              (IMP)YTKACEElementData, &OriginalPageHeaderContent);
    YTKACEInstallInstanceHook(@"YTWatchController", @"displayFirstMealbarInPlayerResponse:withTriggerCondition:",
                              (IMP)YTKACEWatchFirstMealbar, &OriginalWatchFirstMealbar);
    YTKACEInstallInstanceHook(@"YTWatchController", @"displayElementsMealbarInPlayerResponse:withTriggerCondition:",
                              (IMP)YTKACEWatchElementsMealbar, &OriginalWatchElementsMealbar);
    YTKACEInstallInstanceHook(@"YTWatchController", @"displayMealbarAfterAd",
                              (IMP)YTKACEWatchMealbarAfterAd, &OriginalWatchMealbarAfterAd);
    YTKACEInstallInstanceHook(@"YTCommerceEventGroupHandler", @"addEventHandlers",
                              (IMP)YTKACECommerceHandlers, &OriginalCommerceHandlers);
    YTKACEInstallInstanceHook(@"YTInterstitialPromoEventGroupHandler", @"addEventHandlers",
                              (IMP)YTKACEInterstitialHandlers, &OriginalInterstitialHandlers);
    YTKACEInstallInstanceHook(@"YTPromosheetEventGroupHandler", @"addEventHandlers",
                              (IMP)YTKACEPromosheetHandlers, &OriginalPromosheetHandlers);
    NSArray<NSString *> *throttles = @[@"YTPromoThrottleController", @"YTPromoThrottleControllerImpl"];
    IMP canShow[2] = {(IMP)YTKACECanShowPromo0, (IMP)YTKACECanShowPromo1};
    IMP canShowCap[2] = {(IMP)YTKACECanShowPromoCap0, (IMP)YTKACECanShowPromoCap1};
    IMP canShowCaps[2] = {(IMP)YTKACECanShowPromoCaps0, (IMP)YTKACECanShowPromoCaps1};
    for (NSUInteger i = 0; i < 2; i++) {
        YTKACEInstallInstanceHook(throttles[i], @"canShowThrottledPromo",
                                  canShow[i], &OriginalCanShowPromo[i]);
        YTKACEInstallInstanceHook(throttles[i], @"canShowThrottledPromoWithFrequencyCap:",
                                  canShowCap[i], &OriginalCanShowPromoCap[i]);
        YTKACEInstallInstanceHook(throttles[i], @"canShowThrottledPromoWithFrequencyCaps:",
                                  canShowCaps[i], &OriginalCanShowPromoCaps[i]);
    }
    YTKACEInstallInstanceHook(@"YTSurveyController", @"showSurveyWithRenderer:surveyParentResponder:",
                              (IMP)YTKACEShowSurvey, &OriginalShowSurvey);
    YTKACEInstallInstanceHook(@"YTMealbarPromoController",
                              @"showMealbarPromoWithEvent:",
                              (IMP)YTKACEMealbarPromo,
                              &OriginalMealbarPromo);
    YTKACEInstallInstanceHook(@"YTPromosheetController",
                              @"presentPromosheetWithEvent:",
                              (IMP)YTKACEPromosheet,
                              &OriginalPromosheet);
    YTKACEInstallInstanceHook(@"YTUpgradeController", @"showUpgradeDialog",
                              (IMP)YTKACEUpgradeDialog,
                              &OriginalUpgradeDialog);
    YTKACEInstallInstanceHook(@"YTUpgradeController", @"showOldUpgradeDialog",
                              (IMP)YTKACEOldUpgradeDialog,
                              &OriginalOldUpgradeDialog);
    YTKACEInstallInstanceHook(@"YTGlobalConfig", @"shouldShowUpgrade",
                              (IMP)YTKACEShouldShowUpgrade,
                              &OriginalShouldShowUpgrade);
    YTKACEInstallInstanceHook(@"YTGlobalConfig", @"shouldShowUpgradeDialog",
                              (IMP)YTKACEShouldShowUpgradeDialog,
                              &OriginalShouldShowUpgradeDialog);
    YTKACEInstallInstanceHook(@"YTYouThereControllerImpl",
                              @"shouldShowYouTherePrompt",
                              (IMP)YTKACEShouldShowYouThere,
                              &OriginalYouTherePrompt);
    YTKACEInstallInstanceHook(@"YTYouThereControllerImpl", @"showYouTherePrompt",
                              (IMP)YTKACEShowYouThere, &OriginalShowYouThere);
    YTKACEInstallInstanceHook(@"YTYouThereController", @"shouldShowYouTherePrompt",
                              (IMP)YTKACELegacyShouldShowYouThere, &OriginalLegacyShouldShowYouThere);
    YTKACEInstallInstanceHook(@"YTYouThereController", @"showYouTherePrompt",
                              (IMP)YTKACELegacyShowYouThere, &OriginalLegacyShowYouThere);
    YTKACEInstallInstanceHook(@"YTColdConfig", @"enableYouthereCommandsOnIos",
                              (IMP)YTKACEYouThereCommands, &OriginalYouThereCommands);
    YTKACEInstallInstanceHook(@"YTIShowFullscreenInterstitialCommand",
                              @"shouldThrottleInterstitial",
                              (IMP)YTKACEShouldThrottleInterstitial,
                              &OriginalThrottleInterstitial);
}
