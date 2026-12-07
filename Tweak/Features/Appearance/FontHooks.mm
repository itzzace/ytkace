// Classic font: turns off YouTube's condensed "YouTube Marquee" typeface,
// which YouTube is rolling out by server flag for titles and headlines.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>
#import <objc/message.h>
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"

NSString * const YTKACEClassicFontKey = @"YTKACE.Preference.Appearance.ClassicFont";

static NSMutableDictionary<NSString *, NSValue *> *YTKACEFontOriginals;

static IMP YTKACEFontOriginal(id receiver, SEL selector) {
    for (Class cls = object_getClass(receiver); cls != Nil; cls = class_getSuperclass(cls)) {
        NSValue *value = YTKACEFontOriginals[[NSString stringWithFormat:@"%@|%@",
                                              NSStringFromClass(cls), NSStringFromSelector(selector)]];
        if (value != nil) {
            IMP original = NULL;
            [value getValue:&original];
            return original;
        }
    }
    return NULL;
}

static BOOL YTKACEMarqueeFlag(id self, SEL _cmd) {
    if (YTKACEFeatureEnabled(YTKACEClassicFontKey)) return NO;
    IMP original = YTKACEFontOriginal(self, _cmd);
    return original ? ((BOOL (*)(id, SEL))original)(self, _cmd) : NO;
}

static BOOL YTKACEShouldUseMarquee(id self, SEL _cmd, NSInteger role) {
    if (YTKACEFeatureEnabled(YTKACEClassicFontKey)) return NO;
    IMP original = YTKACEFontOriginal(self, _cmd);
    return original ? ((BOOL (*)(id, SEL, NSInteger))original)(self, _cmd, role) : NO;
}

static id YTKACEInitTypographyOverrides(id self, SEL _cmd, BOOL force) {
    if (YTKACEFeatureEnabled(YTKACEClassicFontKey)) force = NO;
    IMP original = YTKACEFontOriginal(self, _cmd);
    return original ? ((id (*)(id, SEL, BOOL))original)(self, _cmd, force) : self;
}

static void YTKACEInstallFontHook(NSString *className, NSString *selectorName, IMP replacement) {
    IMP original = NULL;
    if (!YTKACEInstallInstanceHook(className, selectorName, replacement, &original) ||
        original == NULL || original == replacement) {
        return;
    }
    YTKACEFontOriginals[[NSString stringWithFormat:@"%@|%@", className, selectorName]] =
        [NSValue value:&original withObjCType:@encode(IMP)];
}

// Backstop for paths that skip the flags above: any Marquee font that still
// gets created is swapped for the system font at the same size and weight.
static BOOL YTKACEIsMarqueeName(NSString *name) {
    return [name rangeOfString:@"Marquee" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

static UIFont *YTKACEClassicReplacement(UIFontDescriptor *descriptor, CGFloat size) {
    // Marquee is a variable font, so its weight is usually on the wght axis
    // (100-900) rather than in the traits. With no weight at all, use bold,
    // which is what YouTube's titles used before.
    UIFontWeight value = UIFontWeightBold;
    NSDictionary *axes = descriptor.fontAttributes[@"NSCTFontVariationAttribute"];
    NSNumber *wght = [axes isKindOfClass:NSDictionary.class] ? axes[@(0x77676874)] : nil;
    NSNumber *trait = descriptor.fontAttributes[UIFontDescriptorTraitsAttribute][UIFontWeightTrait];
    if ([wght isKindOfClass:NSNumber.class]) {
        const double w = wght.doubleValue;
        // One step heavier: the condensed font is drawn a weight lighter
        // than the old titles (semibold where they were bold).
        value = w >= 750 ? UIFontWeightBlack : w >= 650 ? UIFontWeightHeavy : w >= 550 ? UIFontWeightBold
              : w >= 450 ? UIFontWeightSemibold : w >= 350 ? UIFontWeightMedium : UIFontWeightRegular;
    } else if ([trait isKindOfClass:NSNumber.class] && trait.doubleValue > 0.01) {
        const double t = trait.doubleValue;
        value = t >= 0.5 ? UIFontWeightBlack : t >= 0.35 ? UIFontWeightHeavy : t >= 0.25 ? UIFontWeightBold
              : t >= 0.15 ? UIFontWeightSemibold : UIFontWeightMedium;
    }
    if (size <= 0.0) size = descriptor.pointSize > 0.0 ? descriptor.pointSize : 17.0;
    return [UIFont systemFontOfSize:size weight:value];
}

static UIFont *YTKACEFontWithName(id self, SEL _cmd, NSString *name, CGFloat size) {
    if (YTKACEIsMarqueeName(name) && YTKACEFeatureEnabled(YTKACEClassicFontKey)) {
        return YTKACEClassicReplacement([UIFontDescriptor fontDescriptorWithName:name size:size], size);
    }
    IMP original = YTKACEFontOriginal(self, _cmd);
    return original ? ((UIFont *(*)(id, SEL, NSString *, CGFloat))original)(self, _cmd, name, size) : nil;
}

static UIFont *YTKACEFontWithDescriptor(id self, SEL _cmd, UIFontDescriptor *descriptor, CGFloat size) {
    NSString *name = descriptor.fontAttributes[UIFontDescriptorNameAttribute]
        ?: descriptor.fontAttributes[UIFontDescriptorFamilyAttribute];
    if ([name isKindOfClass:NSString.class] && YTKACEIsMarqueeName(name) &&
        YTKACEFeatureEnabled(YTKACEClassicFontKey)) {
        return YTKACEClassicReplacement(descriptor, size);
    }
    IMP original = YTKACEFontOriginal(self, _cmd);
    return original ? ((UIFont *(*)(id, SEL, UIFontDescriptor *, CGFloat))original)(self, _cmd, descriptor, size) : nil;
}

static void YTKACEInstallFontClassHook(NSString *selectorName, IMP replacement) {
    IMP original = NULL;
    if (!YTKACEInstallClassHook(@"UIFont", selectorName, replacement, &original) ||
        original == NULL || original == replacement) {
        return;
    }
    YTKACEFontOriginals[[NSString stringWithFormat:@"UIFont|%@", selectorName]] =
        [NSValue value:&original withObjCType:@encode(IMP)];
}

// The fullscreen title used YouTube Sans Bold before the new font, while the
// title under the video used the system font. Both now ask for "YouTube
// Marquee" and are swapped to the system font above, so a large bold system
// font inside the fullscreen controls (which only the title uses) is put back
// to YouTube Sans.
static UIFont *YTKACEYouTubeSansBold(CGFloat size) {
    UIFont *font = [UIFont fontWithName:@"YouTubeSans-Bold" size:size];
    if (font != nil) return font;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURL *URL = [NSBundle.mainBundle URLForResource:@"YouTubeSans-Bold.nohints" withExtension:@"ttf"
                                            subdirectory:@"YouTubeSansBold.bundle"];
        if (URL != nil) CTFontManagerRegisterFontsForURL((__bridge CFURLRef)URL, kCTFontManagerScopeProcess, NULL);
    });
    return [UIFont fontWithName:@"YouTubeSans-Bold" size:size];
}

static BOOL YTKACEInFullscreenControls(UIView *view) {
    for (UIView *current = view; current != nil; current = current.superview) {
        if ([NSStringFromClass(current.class) isEqualToString:@"YTMainAppControlsOverlayView"]) return YES;
    }
    return NO;
}

static IMP YTKACEOrigTextVisible;
static void YTKACETextVisible(id self, SEL _cmd) {
    if (YTKACEOrigTextVisible) ((void (*)(id, SEL))YTKACEOrigTextVisible)(self, _cmd);
    if (!YTKACEFeatureEnabled(YTKACEClassicFontKey)) return;
    // Text nodes are usually layer-backed (no view of their own), so use the
    // view of the nearest node above that has one.
    UIView *view = nil;
    SEL loaded = NSSelectorFromString(@"isNodeLoaded");
    SEL layerBacked = NSSelectorFromString(@"isLayerBacked");
    SEL supernode = NSSelectorFromString(@"supernode");
    for (id node = self; node != nil && view == nil; node = ((id (*)(id, SEL))objc_msgSend)(node, supernode)) {
        if (![node respondsToSelector:layerBacked] || ![node respondsToSelector:loaded]) break;
        if (((BOOL (*)(id, SEL))objc_msgSend)(node, layerBacked)) continue;
        if (!((BOOL (*)(id, SEL))objc_msgSend)(node, loaded)) break;
        view = ((UIView *(*)(id, SEL))objc_msgSend)(node, @selector(view));
    }
    if (!YTKACEInFullscreenControls(view)) return;
    NSAttributedString *text = ((NSAttributedString *(*)(id, SEL))objc_msgSend)(self, @selector(attributedText));
    if (![text isKindOfClass:NSAttributedString.class] || text.length == 0) return;
    __block BOOL changed = NO;
    NSMutableAttributedString *updated = [text mutableCopy];
    [text enumerateAttribute:NSFontAttributeName inRange:NSMakeRange(0, text.length) options:0
                  usingBlock:^(UIFont *font, NSRange range, __unused BOOL *stop) {
        if (![font isKindOfClass:UIFont.class] || font.pointSize < 16.0) return;
        if (![font.fontName hasPrefix:@".SF"]) return;
        // System fonts made with a weight don't carry it in the traits
        // dictionary; the bold trait or the face name does.
        NSString *face = font.fontName.lowercaseString;
        BOOL heavy = (font.fontDescriptor.symbolicTraits & UIFontDescriptorTraitBold) != 0 ||
            [face containsString:@"bold"] || [face containsString:@"heavy"] || [face containsString:@"black"];
        if (!heavy) return;
        UIFont *sans = YTKACEYouTubeSansBold(font.pointSize);
        if (sans == nil) return;
        [updated addAttribute:NSFontAttributeName value:sans range:range];
        changed = YES;
    }];
    if (!changed) return;
    ((void (*)(id, SEL, id))objc_msgSend)(self, @selector(setAttributedText:), updated);
}

void YTKACEInstallFontHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        YTKACEFontOriginals = [NSMutableDictionary dictionary];
        for (NSString *selector in @[@"iosEnableMarqueeFont",
                                     @"iosEnableMarqueeVariableFont",
                                     @"enableYoutubeMarqueeFontForDisplay",
                                     @"enableYoutubeMarqueeFontForHeadline",
                                     @"iosEnableYoutubeMarqueeTypographyMigration",
                                     @"enableYoutubeMarqueeTypographyMigration",
                                     @"enablePivotBarItemProgrammaticTextStylingWithYoutubeMarquee"]) {
            YTKACEInstallFontHook(@"YTColdConfigCrossPlatformCoreClientGlobalConfigImpl", selector,
                                  (IMP)YTKACEMarqueeFlag);
        }
        for (NSString *selector in @[@"crossPlatformCoreClientGlobalConfigIosEnableMarqueeFont",
                                     @"crossPlatformCoreClientGlobalConfigIosEnableMarqueeVariableFont",
                                     @"crossPlatformCoreClientGlobalConfigEnableYoutubeMarqueeFontForDisplay",
                                     @"crossPlatformCoreClientGlobalConfigEnableYoutubeMarqueeFontForHeadline",
                                     @"crossPlatformCoreClientGlobalConfigIosEnableYoutubeMarqueeTypographyMigration",
                                     @"crossPlatformCoreClientGlobalConfigEnablePivotBarItemProgrammaticTextStylingWithYoutubeMarquee"]) {
            YTKACEInstallFontHook(@"YTColdConfig", selector, (IMP)YTKACEMarqueeFlag);
        }
        YTKACEInstallFontHook(@"YTDefaultTypeStyle", @"shouldUseMarqueeFontForFontRole:",
                              (IMP)YTKACEShouldUseMarquee);
        YTKACEInstallFontHook(@"YTTypographyOverrides", @"initWithForceMarqueeTypeface:",
                              (IMP)YTKACEInitTypographyOverrides);
        YTKACEInstallInstanceHook(@"ELMTextNode", @"didEnterVisibleState", (IMP)YTKACETextVisible,
                                  &YTKACEOrigTextVisible);
        YTKACEInstallFontClassHook(@"fontWithName:size:", (IMP)YTKACEFontWithName);
        YTKACEInstallFontClassHook(@"fontWithDescriptor:size:", (IMP)YTKACEFontWithDescriptor);
    });
}
