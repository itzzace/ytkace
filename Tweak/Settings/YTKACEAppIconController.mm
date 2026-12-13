#import "YTKACEAppIconController.h"
#import "../UI/OverlayButtonHost.h"
#import <objc/message.h>
#import "../YTKACE.h"
#import "../Runtime/Localization.h"
#import "../Runtime/Preferences.h"
#import "../UI/Assets.h"
#import "../Features/Downloads/DownloadLog.h"

// Names for the icons YouTube shipped in December 2026; any it adds later show as "Icon N".
static NSString *YTKACEAppIconName(NSString *key) {
    NSDictionary *known = @{@"icon1": @"Neon", @"icon2": @"Paint", @"icon3": @"Chrome", @"icon4": @"Fur",
                            @"icon5": @"Ink", @"icon6": @"Classic", @"icon7": @"Retro TV"};
    if (known[key] != nil) return YTKACELocalized(known[key]);
    NSString *number = [key stringByTrimmingCharactersInSet:NSCharacterSet.letterCharacterSet];
    return [NSString stringWithFormat:@"%@ %@", YTKACELocalized(@"Icon"), number.length ? number : key];
}

static NSDictionary *YTKACEIconsEntry(void) {
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSDictionary *ipad = info[@"CFBundleIcons~ipad"];
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad && [ipad isKindOfClass:NSDictionary.class]) {
        return ipad;
    }
    NSDictionary *phone = info[@"CFBundleIcons"];
    return [phone isKindOfClass:NSDictionary.class] ? phone : @{};
}

// Alternate icon keys in Info.plist order-independent natural order (icon1, icon2, ... icon10).
static NSArray<NSString *> *YTKACEAlternateIconKeys(void) {
    NSDictionary *alternates = YTKACEIconsEntry()[@"CFBundleAlternateIcons"];
    if (![alternates isKindOfClass:NSDictionary.class]) return @[];
    return [alternates.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [a compare:b options:NSNumericSearch];
    }];
}

static UIImage *YTKACEIconImage(NSString *_Nullable key) {
    NSArray *files = nil;
    if (key.length != 0) {
        files = YTKACEIconsEntry()[@"CFBundleAlternateIcons"][key][@"CFBundleIconFiles"];
    } else {
        NSDictionary *primary = YTKACEIconsEntry()[@"CFBundlePrimaryIcon"];
        NSString *name = primary[@"CFBundleIconName"];
        UIImage *image = name.length ? [UIImage imageNamed:name] : nil;
        if (image != nil) return image;
        files = primary[@"CFBundleIconFiles"];
    }
    for (NSString *file in [files isKindOfClass:NSArray.class] ? files.reverseObjectEnumerator.allObjects : @[]) {
        UIImage *image = [UIImage imageNamed:file];
        if (image != nil) return image;
    }
    return key.length ? [UIImage imageNamed:key] : nil;
}

NSString *const YTKACEAppIconKey = @"YTKACE.AppIcon";

// Some installs change the icon fine but always report nil, so remember the pick too.
static NSString *const YTKACEPickedIconKey = @"YTKACE.AppIconName";

static NSString *YTKACECurrentIconKey(void) {
    NSString *current = UIApplication.sharedApplication.alternateIconName;
    if (current.length) return current;
    NSString *picked = [NSUserDefaults.standardUserDefaults stringForKey:YTKACEPickedIconKey];
    return [YTKACEAlternateIconKeys() containsObject:picked] ? picked : @"";
}

NSString *YTKACECurrentAppIconTitle(void) {
    NSString *current = YTKACECurrentIconKey();
    return current.length ? YTKACEAppIconName(current) : YTKACELocalized(@"Default");
}

// The icon at row size with iOS's rounded corners; the one in use gets a check badge.
static UIImage *YTKACEIconRowImage(NSString *key, BOOL current) {
    UIImage *image = YTKACEIconImage(key);
    const CGFloat side = 28.0;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side + 4.0, side + 4.0)];
    UIImage *drawn = [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *context) {
        CGRect frame = CGRectMake(0, 2.0, side, side);
        UIBezierPath *clip = [UIBezierPath bezierPathWithRoundedRect:frame cornerRadius:side * 0.225];
        CGContextSaveGState(UIGraphicsGetCurrentContext());
        [clip addClip];
        if (image != nil) [image drawInRect:frame];
        else { [UIColor.systemGrayColor setFill]; UIRectFill(frame); }
        CGContextRestoreGState(UIGraphicsGetCurrentContext());
        if (current) {
            CGRect badge = CGRectMake(side - 10.0, side - 8.0, 14.0, 14.0);
            [UIColor.blackColor setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectInset(badge, -1.5, -1.5)] fill];
            [YTKACEAccentColor() setFill];
            [[UIBezierPath bezierPathWithOvalInRect:badge] fill];
            UIImage *check = [[UIImage systemImageNamed:@"checkmark"
                withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:7.0 weight:UIImageSymbolWeightBold]]
                imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
            [check drawInRect:CGRectInset(badge, 3.5, 3.5)];
        }
    }];
    return [drawn imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

void YTKACEPresentAppIconMenu(UIViewController *presenter, void (^changed)(void)) {
    Class actionClass = NSClassFromString(@"YTActionSheetAction");
    SEL makeAction = NSSelectorFromString(@"actionWithTitle:iconImage:style:handler:");
    id sheet = [actionClass respondsToSelector:makeAction] ? YTKACEMakeSheet(nil, nil) : nil;
    if (sheet == nil) return;
    NSString *current = YTKACECurrentIconKey();
    NSArray<NSString *> *keys = [@[@""] arrayByAddingObjectsFromArray:YTKACEAlternateIconKeys()];
    NSMutableDictionary<NSString *, UIImage *> *images = [NSMutableDictionary dictionary];
    for (NSString *key in keys) {
        NSString *title = key.length ? YTKACEAppIconName(key) : YTKACELocalized(@"Default");
        images[title] = YTKACEIconRowImage(key, [key isEqualToString:current]);
        dispatch_block_t pick = ^{
            UIApplication *app = UIApplication.sharedApplication;
            if ([YTKACECurrentIconKey() isEqualToString:key]) return;
            [app setAlternateIconName:key.length ? key : nil completionHandler:^(NSError *error) {
                YTKACEDownloadLog(@"icon", @"set %@ error=%@", key.length ? key : @"default",
                                  error.localizedDescription ?: @"none");
                if (error == nil) {
                    [NSUserDefaults.standardUserDefaults setObject:key forKey:YTKACEPickedIconKey];
                }
                if (changed != nil) dispatch_async(dispatch_get_main_queue(), changed);
            }];
        };
        // This constructor can turn off YouTube's automatic icon tint, so the icons keep their colours.
        SEL coloured = NSSelectorFromString(@"actionWithTitle:titleColor:iconImage:iconColor:"
                                            "disableAutomaticButtonColor:accessibilityIdentifier:handler:");
        id action = [actionClass respondsToSelector:coloured]
            ? ((id (*)(id, SEL, id, id, id, id, BOOL, id, id))objc_msgSend)(
                actionClass, coloured, title, UIColor.labelColor, images[title], nil, YES, nil, pick)
            : ((id (*)(id, SEL, id, id, NSInteger, id))objc_msgSend)(
                actionClass, makeAction, title, images[title], 0, pick);
        SEL addAction = NSSelectorFromString(@"addAction:");
        if ([sheet respondsToSelector:addAction]) ((void (*)(id, SEL, id))objc_msgSend)(sheet, addAction, action);
    }
    YTKACESetSheetRowImages(images);
    YTKACEShowSheet(sheet, presenter);
}
