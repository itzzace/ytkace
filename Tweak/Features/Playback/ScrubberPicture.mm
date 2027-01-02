#import "ScrubberPicture.h"
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"
#import "../../UI/Notice.h"
#import "../../UI/OverlayButtonHost.h"
#import "../Downloads/DownloadLog.h"

#import <ImageIO/ImageIO.h>
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>

// A photo or GIF in place of the progress bar's dot. YouTube's dot is one small
// view that it moves, grows and fades itself. The picture sits inside it, so it
// follows along without being placed again.

// The time the picture was chosen, or 0 when there is none.
static NSString * const YTKACEPictureKey = @"YTKACE.Preference.Progress.ScrubberPicture";
static NSString * const YTKACEPictureSizeKey = @"YTKACE.Preference.Progress.ScrubberPictureSize";
static const size_t YTKACEPictureFrameLimit = 200;
static const size_t YTKACEPicturePixels = 150;

static NSURL *YTKACEPictureURL(void) {
    return [YTKACEApplicationSupportDirectory() URLByAppendingPathComponent:@"ScrubberPicture"];
}

static double YTKACEPictureStamp(void) {
    return YTKACEMasterEnabled() ? [YTKACEPreferenceObject(YTKACEPictureKey) doubleValue] : 0.0;
}

#pragma mark - Loading

@interface YTKACEScrubberFrames : NSObject
@property(nonatomic, strong) NSArray *images;
@property(nonatomic, strong) NSArray<NSNumber *> *starts;
@property(nonatomic) NSTimeInterval length;
@end
@implementation YTKACEScrubberFrames
@end

static NSTimeInterval YTKACEFrameTime(CGImageSourceRef source, size_t index) {
    NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, index, NULL));
    // GIF, animated PNG and WebP each keep the time in their own group, under the same name.
    for (id group in properties.allValues) {
        if (![group isKindOfClass:NSDictionary.class]) continue;
        for (NSString *name in @[@"UnclampedDelayTime", @"DelayTime"]) {
            const double time = [group[name] doubleValue];
            // Like browsers: no time, or almost none, means a tenth of a second.
            if (time > 0.0) return time < 0.011 ? 0.1 : time;
        }
    }
    return 0.1;
}

static YTKACEScrubberFrames *YTKACEReadFrames(CGImageSourceRef source) {
    const size_t count = MIN(CGImageSourceGetCount(source), YTKACEPictureFrameLimit);
    NSDictionary *options = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (id)kCGImageSourceShouldCacheImmediately: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @(YTKACEPicturePixels)
    };
    NSMutableArray *images = [NSMutableArray array];
    NSMutableArray<NSNumber *> *times = [NSMutableArray array];
    NSTimeInterval length = 0.0;
    for (size_t index = 0; index < count; index++) {
        id image = CFBridgingRelease(CGImageSourceCreateThumbnailAtIndex(source, index, (__bridge CFDictionaryRef)options));
        if (image == nil) continue;
        [images addObject:image];
        [times addObject:@(length)];
        length += YTKACEFrameTime(source, index);
    }
    if (images.count == 0) return nil;
    YTKACEScrubberFrames *frames = [YTKACEScrubberFrames new];
    frames.images = images;
    frames.length = length;
    NSMutableArray *starts = [NSMutableArray array];
    for (NSNumber *time in times) [starts addObject:@(time.doubleValue / length)];
    [starts addObject:@1.0];
    frames.starts = starts;
    return frames;
}

// The current picture's frames. They are read once in the background; done runs then.
static YTKACEScrubberFrames *YTKACEFrames(dispatch_block_t done) {
    static YTKACEScrubberFrames *current;
    static double loaded, loading;
    const double stamp = YTKACEPictureStamp();
    if (loaded == stamp) return current;
    if (loading == stamp) return nil;
    loading = stamp;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)YTKACEPictureURL(), NULL);
        YTKACEScrubberFrames *frames = source != NULL ? YTKACEReadFrames(source) : nil;
        if (source != NULL) CFRelease(source);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (loading != stamp) return;
            current = frames;
            loaded = stamp;
            YTKACEDebugLog(@"scrubber", @"picture ready, %lu frames, %.2fs", (unsigned long)frames.images.count, frames.length);
            done();
        });
    });
    return nil;
}

#pragma mark - Showing

static const void *YTKACEPictureLayerAssociation = &YTKACEPictureLayerAssociation;
static const void *YTKACEPictureShownAssociation = &YTKACEPictureShownAssociation;
static const void *YTKACEDotColorAssociation = &YTKACEDotColorAssociation;

static void YTKACERefreshDot(UIView *dot) {
    [dot setNeedsLayout];
    // On older versions the bar places the picture.
    [dot.superview setNeedsLayout];
}

// The dots on screen, so a change in settings shows on a video that is already open.
static NSHashTable<UIView *> *YTKACEDots(void) {
    static NSHashTable *dots;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dots = [NSHashTable weakObjectsHashTable];
        [NSNotificationCenter.defaultCenter addObserverForName:YTKACEPreferencesDidChangeNotification object:nil
            queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
            for (UIView *dot in dots.allObjects) YTKACERefreshDot(dot);
        }];
    });
    return dots;
}

// grown is how many times YouTube enlarges the dot while it shows.
static void YTKACEShowPicture(UIView *dot, CGFloat grown) {
    [YTKACEDots() addObject:dot];
    CALayer *picture = objc_getAssociatedObject(dot, YTKACEPictureLayerAssociation);
    const double stamp = YTKACEPictureStamp();
    if (stamp == 0.0) {
        if (picture == nil) return;
        [picture removeFromSuperlayer];
        objc_setAssociatedObject(dot, YTKACEPictureLayerAssociation, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(dot, YTKACEPictureShownAssociation, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        dot.backgroundColor = objc_getAssociatedObject(dot, YTKACEDotColorAssociation);
        return;
    }
    __weak UIView *weakDot = dot;
    YTKACEScrubberFrames *frames = YTKACEFrames(^{ YTKACERefreshDot(weakDot); });
    if (frames == nil) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (picture == nil) {
        picture = [CALayer layer];
        picture.contentsGravity = kCAGravityResizeAspect;
        [dot.layer addSublayer:picture];
        objc_setAssociatedObject(dot, YTKACEPictureLayerAssociation, picture, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (![objc_getAssociatedObject(dot, YTKACEPictureShownAssociation) isEqual:@(stamp)]) {
        objc_setAssociatedObject(dot, YTKACEPictureShownAssociation, @(stamp), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        picture.contents = frames.images.firstObject;
        [picture removeAllAnimations];
        if (frames.images.count > 1) {
            CAKeyframeAnimation *play = [CAKeyframeAnimation animationWithKeyPath:@"contents"];
            play.values = frames.images;
            play.keyTimes = frames.starts;
            play.calculationMode = kCAAnimationDiscrete;
            play.duration = frames.length;
            play.repeatCount = HUGE_VALF;
            // Otherwise iOS drops it when the app goes to the background.
            play.removedOnCompletion = NO;
            [picture addAnimation:play forKey:@"play"];
        }
    }
    const double chosen = [YTKACEPreferenceObject(YTKACEPictureSizeKey) doubleValue];
    const CGFloat size = (chosen > 0.0 ? chosen : 32.0) / grown;
    picture.bounds = CGRectMake(0.0, 0.0, size, size);
    picture.position = CGPointMake(CGRectGetMidX(dot.bounds), CGRectGetMidY(dot.bounds));
    [CATransaction commit];
    if (dot.backgroundColor != nil && ![dot.backgroundColor isEqual:UIColor.clearColor]) {
        objc_setAssociatedObject(dot, YTKACEDotColorAssociation, dot.backgroundColor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        dot.backgroundColor = UIColor.clearColor;
    }
}

static IMP OriginalDotLayout;
static IMP OriginalDotSetBackground;

static void YTKACEDotLayout(UIView *receiver, SEL selector) {
    ((void (*)(id, SEL))OriginalDotLayout)(receiver, selector);
    YTKACEShowPicture(receiver, 1.0);
}

static void YTKACEDotSetBackground(UIView *receiver, SEL selector, UIColor *color) {
    const BOOL covered = color != nil && ![color isEqual:UIColor.clearColor] &&
        objc_getAssociatedObject(receiver, YTKACEPictureLayerAssociation) != nil && YTKACEPictureStamp() != 0.0;
    if (covered) objc_setAssociatedObject(receiver, YTKACEDotColorAssociation, color, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ((void (*)(id, SEL, id))OriginalDotSetBackground)(receiver, selector, covered ? UIColor.clearColor : color);
}

// Older YouTube versions: the dot is a plain round view right in the bar.
void YTKACEShowScrubberPictureInBar(UIView *bar) {
    for (UIView *view in bar.subviews) {
        // Its corners are rounded a moment after it grows, so any rounding will do.
        const CGSize size = view.bounds.size;
        if (view.class != UIView.class || size.width != size.height || size.width <= 0.0 ||
            size.width > 40.0 || view.layer.cornerRadius <= 0.0) continue;
        // A 2 point dot that is enlarged to 12.
        YTKACEShowPicture(view, MAX(12.0 / size.width, 1.0));
        if (YTKACEPictureStamp() != 0.0) view.clipsToBounds = NO;
    }
}

__attribute__((constructor)) static void YTKACEInstallScrubberPicture(void) {
    YTKACEInstallInstanceHook(@"YTPlayerBarScrubberDotView", @"layoutSubviews",
                              (IMP)YTKACEDotLayout, &OriginalDotLayout);
    YTKACEInstallInstanceHook(@"YTPlayerBarScrubberDotView", @"setBackgroundColor:",
                              (IMP)YTKACEDotSetBackground, &OriginalDotSetBackground);
}

#pragma mark - Choosing

UIImage *YTKACEScrubberPicturePreview(void) {
    static UIImage *preview;
    static double shown;
    const double stamp = [YTKACEPreferenceObject(YTKACEPictureKey) doubleValue];
    if (stamp == shown) return preview;
    shown = stamp;
    preview = nil;
    CGImageSourceRef source = stamp != 0.0 ? CGImageSourceCreateWithURL((__bridge CFURLRef)YTKACEPictureURL(), NULL) : NULL;
    if (source == NULL) return nil;
    id image = CFBridgingRelease(CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)@{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @(YTKACEPicturePixels)
    }));
    CFRelease(source);
    if (image != nil) preview = [UIImage imageWithCGImage:(__bridge CGImageRef)image];
    return preview;
}

@interface YTKACEScrubberPicker : NSObject <PHPickerViewControllerDelegate>
@property(nonatomic, copy) dispatch_block_t done;
@end

static YTKACEScrubberPicker *YTKACEActivePicker;

@implementation YTKACEScrubberPicker

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    YTKACEActivePicker = nil;
    NSItemProvider *item = results.firstObject.itemProvider;
    if (item == nil) return;
    NSString *type = [item hasItemConformingToTypeIdentifier:UTTypeGIF.identifier] ? UTTypeGIF.identifier : UTTypeImage.identifier;
    dispatch_block_t done = self.done;
    [item loadDataRepresentationForTypeIdentifier:type completionHandler:^(NSData *data, __unused NSError *error) {
        CGImageSourceRef source = data != nil ? CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL) : NULL;
        const BOOL usable = source != NULL && CGImageSourceGetCount(source) != 0 &&
            [data writeToURL:YTKACEPictureURL() atomically:YES];
        if (source != NULL) CFRelease(source);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!usable) {
                YTKACEShowNotice(YTKACELocalized(@"This picture can't be used."));
                return;
            }
            YTKACESetPreferenceObject(YTKACEPictureKey, @(NSDate.date.timeIntervalSince1970));
            if (done != nil) done();
        });
    }];
}

@end

void YTKACEChooseScrubberPicture(UIViewController *presenter, UIView *source, dispatch_block_t done) {
    dispatch_block_t choose = ^{
        PHPickerConfiguration *configuration = [PHPickerConfiguration new];
        configuration.filter = PHPickerFilter.imagesFilter;
        // As stored, so a GIF keeps its frames.
        configuration.preferredAssetRepresentationMode = PHPickerConfigurationAssetRepresentationModeCurrent;
        YTKACEActivePicker = [YTKACEScrubberPicker new];
        YTKACEActivePicker.done = done;
        PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:configuration];
        picker.delegate = YTKACEActivePicker;
        [presenter presentViewController:picker animated:YES completion:nil];
    };
    if ([YTKACEPreferenceObject(YTKACEPictureKey) doubleValue] == 0.0) {
        choose();
        return;
    }
    YTKACEPresentNativeSheet(nil, nil, source, @[
        @{@"title": YTKACELocalized(@"Choose Photo or GIF"), @"icon": [UIImage systemImageNamed:@"photo"], @"handler": choose},
        @{@"title": YTKACELocalized(@"Remove"), @"icon": [UIImage systemImageNamed:@"trash"], @"handler": ^{
            [NSFileManager.defaultManager removeItemAtURL:YTKACEPictureURL() error:nil];
            YTKACESetPreferenceObject(YTKACEPictureKey, @0);
            if (done != nil) done();
        }}
    ]);
}
