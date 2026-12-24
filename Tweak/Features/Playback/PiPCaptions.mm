// Captions in picture in picture. The PiP window only shows the video picture,
// and YouTube's captions are views on top of the player, so they stay behind.
// While PiP is on, the text of YouTube's caption lines is read a few times a
// second and drawn as our own label at the bottom of the PiP video view, which
// lives in this app (AVKit's PiP layer view), sized to the PiP window.
#import <AVKit/AVKit.h>
#import <MediaAccessibility/MediaAccessibility.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"
#import "../Downloads/YTKACEDownloadPlayerController.h"

NSString * const YTKACEPiPCaptionsKey = @"YTKACE.Preference.Player.PiPCaptions";

#define YTKACEPiPCaptionsLog(...) YTKACEDebugLog(@"pipcaptions", __VA_ARGS__)

#pragma mark - YouTube's captions

// Every caption overlay YouTube has made; the one showing text is read.
static NSHashTable<UIView *> *YTKACECaptionOverlays;

static void YTKACECollectCaptionLines(UIView *view, NSMutableArray<NSString *> *lines, NSUInteger depth) {
    if (depth > 8 || view.hidden || view.alpha < 0.01) return;
    if ([NSStringFromClass(view.class) isEqualToString:@"YTCaptionLineLabel"] && [view isKindOfClass:UILabel.class]) {
        NSString *text = [((UILabel *)view).text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (text.length != 0 && ![lines.lastObject isEqualToString:text]) [lines addObject:text];
        return;
    }
    for (UIView *subview in view.subviews) YTKACECollectCaptionLines(subview, lines, depth + 1);
}

// One caption window (a speaker's cue) is one paragraph: its lines are joined
// with a space so they wrap to the PiP window's width, not YouTube's player's.
static void YTKACECollectCaptionWindows(UIView *view, NSMutableArray<NSString *> *cues, NSUInteger depth) {
    if (depth > 8 || view.hidden || view.alpha < 0.01) return;
    if ([NSStringFromClass(view.class) isEqualToString:@"YTCaptionWindowView"]) {
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        YTKACECollectCaptionLines(view, lines, 0);
        // Hand-made captions can show the same cue in two windows at once (#382): once is enough.
        NSString *cue = [lines componentsJoinedByString:@" "];
        if (cue.length != 0 && ![cues containsObject:cue]) [cues addObject:cue];
        else if (cue.length != 0) YTKACEPiPCaptionsLog(@"skipped a repeated cue: %@", cue);
        return;
    }
    for (UIView *subview in view.subviews) YTKACECollectCaptionWindows(subview, cues, depth + 1);
}

// Turning captions off (CC) only hides the overlay: YouTube keeps filling it.
static BOOL YTKACECaptionsTurnedOff(UIView *overlay) {
    SEL enabled = NSSelectorFromString(@"captionsEnabled");
    for (UIResponder *r = overlay.nextResponder; r != nil; r = r.nextResponder) {
        if (![NSStringFromClass(r.class) isEqualToString:@"YTMainAppVideoPlayerOverlayViewController"]) continue;
        return [r respondsToSelector:enabled] && !((BOOL (*)(id, SEL))objc_msgSend)(r, enabled);
    }
    return NO;
}

static NSString *YTKACECurrentCaptionText(void) {
    for (UIView *overlay in YTKACECaptionOverlays.allObjects) {
        if (YTKACECaptionsTurnedOff(overlay)) continue;
        NSMutableArray<NSString *> *cues = [NSMutableArray array];
        for (UIView *subview in overlay.subviews) YTKACECollectCaptionWindows(subview, cues, 0);
        if (cues.count != 0) return [cues componentsJoinedByString:@"\n"];
    }
    return nil;
}

static IMP YTKACEOrigCaptionOverlayMoveToWindow;

static void YTKACECaptionOverlayMoveToWindow(UIView *self, SEL _cmd) {
    ((void (*)(id, SEL))YTKACEOrigCaptionOverlayMoveToWindow)(self, _cmd);
    if (self.window != nil) [YTKACECaptionOverlays addObject:self];
}

#pragma mark - The PiP window

// The caption style picked in iOS Settings > Accessibility > Subtitles & Captioning,
// which YouTube's own captions follow.
typedef struct {
    UIColor *text;
    UIColor *background;
    UIColor *window;
    CGFloat windowRadius;
    MACaptionAppearanceTextEdgeStyle edge;
    NSString *font;
    CGFloat scale;
} YTKACECaptionStyle;

static UIColor *YTKACECaptionColor(CGColorRef color, CGFloat opacity, UIColor *fallback) {
    UIColor *base = color != NULL ? [UIColor colorWithCGColor:color] : fallback;
    if (color != NULL) CGColorRelease(color);
    return [base colorWithAlphaComponent:opacity];
}

static YTKACECaptionStyle YTKACECurrentCaptionStyle(void) {
    const MACaptionAppearanceDomain domain = kMACaptionAppearanceDomainUser;
    YTKACECaptionStyle style;
    style.text = YTKACECaptionColor(MACaptionAppearanceCopyForegroundColor(domain, NULL),
                                    MACaptionAppearanceGetForegroundOpacity(domain, NULL), UIColor.whiteColor);
    style.background = YTKACECaptionColor(MACaptionAppearanceCopyBackgroundColor(domain, NULL),
                                          MACaptionAppearanceGetBackgroundOpacity(domain, NULL), UIColor.blackColor);
    style.window = YTKACECaptionColor(MACaptionAppearanceCopyWindowColor(domain, NULL),
                                      MACaptionAppearanceGetWindowOpacity(domain, NULL), UIColor.blackColor);
    style.windowRadius = MACaptionAppearanceGetWindowRoundedCornerRadius(domain, NULL);
    style.edge = MACaptionAppearanceGetTextEdgeStyle(domain, NULL);
    CTFontDescriptorRef font = MACaptionAppearanceCopyFontDescriptorForStyle(domain, NULL, kMACaptionAppearanceFontStyleDefault);
    style.font = nil;
    if (font != NULL) {
        style.font = (__bridge_transfer NSString *)CTFontDescriptorCopyAttribute(font, kCTFontNameAttribute);
        CFRelease(font);
    }
    const CGFloat scale = MACaptionAppearanceGetRelativeCharacterSize(domain, NULL);
    style.scale = scale > 0.0 ? MAX(0.5, MIN(2.0, scale)) : 1.0;
    return style;
}

@interface YTKACEPiPCaptionView : UIView
@property (nonatomic, strong) UIView *box;
@property (nonatomic, strong) UILabel *label;
@property (nonatomic, copy) NSString *text;
@end

@implementation YTKACEPiPCaptionView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self == nil) return nil;
    self.userInteractionEnabled = NO;
    self.backgroundColor = UIColor.clearColor;
    _box = [UIView new];
    _box.layer.masksToBounds = YES;
    _box.hidden = YES;
    [self addSubview:_box];
    _label = [UILabel new];
    _label.textAlignment = NSTextAlignmentCenter;
    _label.numberOfLines = 0;
    _label.lineBreakMode = NSLineBreakByWordWrapping;
    _label.layer.cornerRadius = 4.0;
    _label.layer.masksToBounds = YES;
    _label.hidden = YES;
    [_box addSubview:_label];
    return self;
}

- (void)setText:(NSString *)text {
    if ((text == nil && _text == nil) || [text isEqualToString:_text]) return;
    _text = [text copy];
    self.box.hidden = text.length == 0;
    self.label.hidden = text.length == 0;
    [self setNeedsLayout];
}

- (NSAttributedString *)styledText:(YTKACECaptionStyle)style size:(CGFloat)size {
    UIFont *font = nil;
    if (style.font.length != 0 && ![style.font hasPrefix:@"."]) font = [UIFont fontWithName:style.font size:size];
    if (font == nil) font = [UIFont systemFontOfSize:size weight:UIFontWeightSemibold];
    NSMutableParagraphStyle *paragraph = [NSMutableParagraphStyle new];
    paragraph.alignment = NSTextAlignmentCenter;
    paragraph.lineBreakMode = NSLineBreakByWordWrapping;
    NSMutableDictionary *attributes = [@{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: style.text,
        NSParagraphStyleAttributeName: paragraph,
    } mutableCopy];
    const CGFloat unit = MAX(1.0, size / 14.0);
    NSShadow *shadow = [NSShadow new];
    switch (style.edge) {
        case kMACaptionAppearanceTextEdgeStyleDropShadow:
            shadow.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.9];
            shadow.shadowOffset = CGSizeMake(unit * 1.5, unit * 1.5);
            shadow.shadowBlurRadius = unit * 2.0;
            attributes[NSShadowAttributeName] = shadow;
            break;
        case kMACaptionAppearanceTextEdgeStyleRaised:
            shadow.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.9];
            shadow.shadowOffset = CGSizeMake(unit, unit);
            attributes[NSShadowAttributeName] = shadow;
            break;
        case kMACaptionAppearanceTextEdgeStyleDepressed:
            shadow.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.9];
            shadow.shadowOffset = CGSizeMake(-unit, -unit);
            attributes[NSShadowAttributeName] = shadow;
            break;
        case kMACaptionAppearanceTextEdgeStyleUniform:
            // A negative width draws the outline and still fills the text.
            attributes[NSStrokeColorAttributeName] = UIColor.blackColor;
            attributes[NSStrokeWidthAttributeName] = @(-3.0);
            break;
        default:
            break;
    }
    return [[NSAttributedString alloc] initWithString:self.text attributes:attributes];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    const CGSize size = self.bounds.size;
    if (self.text.length == 0 || size.width < 1.0 || size.height < 1.0) return;
    const YTKACECaptionStyle style = YTKACECurrentCaptionStyle();
    self.label.backgroundColor = style.background;
    self.box.backgroundColor = style.window;
    self.box.layer.cornerRadius = style.windowRadius;
    // Scales with the window: readable in a small PiP, not huge in a big one. The
    // narrower fit decides, so a tall PiP (vertical video) goes by its width.
    CGFloat fontSize = MAX(9.0, MIN(20.0, MIN(size.height * 0.06, size.width * 0.075))) * style.scale;
    // The whole caption always shows: a long one in a small window gets smaller
    // text rather than lines cut off. It may take up to about half the window.
    const CGFloat maxWidth = size.width * 0.92, maxHeight = size.height * 0.5;
    CGFloat padding = 0.0;
    CGSize fit = CGSizeZero;
    for (;;) {
        self.label.attributedText = [self styledText:style size:fontSize];
        padding = fontSize * 0.35;
        fit = [self.label sizeThatFits:CGSizeMake(maxWidth - 2.0 * padding, CGFLOAT_MAX)];
        if (ceil(fit.height) + padding <= maxHeight || fontSize <= 6.0) break;
        fontSize -= 0.5;
    }
    fit.width = MIN(ceil(fit.width) + 2.0 * padding, maxWidth);
    fit.height = MIN(ceil(fit.height) + padding, maxHeight);
    // The window, when the style has one, sits a little out from the text.
    const CGFloat edge = CGColorGetAlpha(style.window.CGColor) > 0.01 ? padding : 0.0;
    const CGFloat boxWidth = MIN(fit.width + 2.0 * edge, size.width), boxHeight = fit.height + 2.0 * edge;
    self.box.frame = CGRectMake((size.width - boxWidth) * 0.5,
                                size.height - boxHeight - MAX(4.0, size.height * 0.05), boxWidth, boxHeight);
    self.label.frame = CGRectMake((boxWidth - fit.width) * 0.5, edge, fit.width, fit.height);
    static NSUInteger styleLogs;
    if (styleLogs++ < 3) {
        YTKACEPiPCaptionsLog(@"style text=%@ background=%@ window=%@ edge=%ld font=%@ scale=%.2f",
                             style.text, style.background, style.window, (long)style.edge,
                             style.font ?: @"default", style.scale);
    }
}
@end

static YTKACEPiPCaptionView *YTKACEPiPCaptions;
static NSTimer *YTKACEPiPCaptionsTimer;
static NSUInteger YTKACEPiPActiveCount;
static NSUInteger YTKACEPiPTextLogs;

static BOOL YTKACEIsPiPVideoView(UIView *view) {
    NSString *name = NSStringFromClass(view.class);
    return [name hasPrefix:@"AVPictureInPicture"] && [name hasSuffix:@"LayerView"];
}

static void YTKACEFindPiPVideoViews(UIView *view, NSMutableArray<UIView *> *found, NSUInteger depth) {
    if (depth > 30) return;
    if (YTKACEIsPiPVideoView(view)) {
        [found addObject:view];
        return;
    }
    for (UIView *subview in view.subviews) YTKACEFindPiPVideoViews(subview, found, depth + 1);
}

static NSArray<UIWindow *> *YTKACEAllWindows(void) {
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class]) [windows addObjectsFromArray:((UIWindowScene *)scene).windows];
    }
    return windows;
}

// AVKit's PiP views, as they go on screen (see YTKACEPiPViewRegister).
static NSHashTable<UIView *> *YTKACEPiPViews;

static NSString *YTKACEDescribeView(UIView *view) {
    return [NSString stringWithFormat:@"%@ %@ in %@%@", NSStringFromClass(view.class), NSStringFromCGRect(view.bounds),
            NSStringFromClass(view.window.class), view.window.hidden ? @"(hidden)" : @""];
}

// The PiP video: AVKit's view in a window of its own. Views on screen and with a
// size come first, and one outside YouTube's own windows wins over one inside.
static UIView *YTKACEPiPVideoView(BOOL log) {
    NSMutableArray<UIView *> *candidates = [NSMutableArray arrayWithArray:YTKACEPiPViews.allObjects];
    NSMutableArray<UIView *> *searched = [NSMutableArray array];
    for (UIWindow *window in YTKACEAllWindows()) YTKACEFindPiPVideoViews(window, searched, 0);
    for (UIView *view in searched) if (![candidates containsObject:view]) [candidates addObject:view];
    UIView *best = nil;
    NSInteger bestScore = -1;
    for (UIView *view in candidates) {
        if (view.window == nil || view.bounds.size.width < 1.0 || view.bounds.size.height < 1.0) continue;
        NSInteger score = 1;
        if (!view.window.hidden) score += 1;
        if (![NSStringFromClass(view.window.class) hasPrefix:@"YT"]) score += 2;
        if (score > bestScore) {
            bestScore = score;
            best = view;
        }
    }
    if (log) {
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        for (UIView *view in candidates) [names addObject:YTKACEDescribeView(view)];
        YTKACEPiPCaptionsLog(@"PiP views (%lu registered, %lu found in windows): %@", (unsigned long)YTKACEPiPViews.count,
                             (unsigned long)searched.count, names.count ? [names componentsJoinedByString:@" | "] : @"none");
    }
    return best;
}

static IMP YTKACEOrigPiPViewMoveToWindow[2];

static void YTKACEPiPViewRegister(UIView *view) {
    if (view.window != nil) [YTKACEPiPViews addObject:view];
}

static void YTKACEPiPViewMoveToWindow0(UIView *self, SEL _cmd) {
    ((void (*)(id, SEL))YTKACEOrigPiPViewMoveToWindow[0])(self, _cmd);
    YTKACEPiPViewRegister(self);
}

static void YTKACEPiPViewMoveToWindow1(UIView *self, SEL _cmd) {
    ((void (*)(id, SEL))YTKACEOrigPiPViewMoveToWindow[1])(self, _cmd);
    YTKACEPiPViewRegister(self);
}

static void YTKACELogWindows(void) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (UIWindow *window in YTKACEAllWindows()) {
        [names addObject:[NSString stringWithFormat:@"%@%@ %@", NSStringFromClass(window.class),
                          window.hidden ? @"(hidden)" : @"", NSStringFromCGRect(window.frame)]];
    }
    YTKACEPiPCaptionsLog(@"no PiP video view; windows: %@", [names componentsJoinedByString:@", "]);
}

BOOL YTKACEPiPOwnPlayerActive(void); // PiPControls.mm
NSString *YTKACEPiPOwnCaptionText(void);

static void YTKACEPiPCaptionsTick(void) {
    if (!YTKACEFeatureEnabled(YTKACEPiPCaptionsKey)) {
        [YTKACEPiPCaptions removeFromSuperview];
        return;
    }
    UIView *host = YTKACEPiPCaptions.superview;
    if (host == nil || host.window == nil) {
        static NSUInteger misses;
        const BOOL log = misses % 10 == 0;
        host = YTKACEPiPVideoView(log);
        if (host == nil) {
            if (log) YTKACELogWindows();
            misses++;
            return;
        }
        misses = 0;
        if (YTKACEPiPCaptions == nil) YTKACEPiPCaptions = [[YTKACEPiPCaptionView alloc] initWithFrame:CGRectZero];
        [host addSubview:YTKACEPiPCaptions];
        YTKACEPiPCaptionsLog(@"attached to %@", YTKACEDescribeView(host));
    }
    if (!CGRectEqualToRect(YTKACEPiPCaptions.frame, host.bounds)) YTKACEPiPCaptions.frame = host.bounds;
    if (host.subviews.lastObject != YTKACEPiPCaptions) [host bringSubviewToFront:YTKACEPiPCaptions];
    // YouTube's captions only go with YouTube's own picture. While YTKACE's own player is in PiP,
    // YouTube's is paused, so the track is timed by the player in PiP. A download has none.
    NSString *text = YTKACELibraryPiP.sharedPiP.active ? nil
        : YTKACEPiPOwnPlayerActive() ? YTKACEPiPOwnCaptionText() : YTKACECurrentCaptionText();
    if (![text isEqualToString:YTKACEPiPCaptions.text] && !(text == nil && YTKACEPiPCaptions.text == nil)) {
        if (YTKACEPiPTextLogs < 12) {
            YTKACEPiPTextLogs++;
            YTKACEPiPCaptionsLog(@"text (%lu overlays): %@", (unsigned long)YTKACECaptionOverlays.count,
                                 text ?: @"(none)");
        }
        YTKACEPiPCaptions.text = text;
    }
}

static void YTKACEPiPCaptionsSetActive(BOOL active) {
    if (active) {
        YTKACEPiPActiveCount++;
    } else if (YTKACEPiPActiveCount != 0) {
        YTKACEPiPActiveCount--;
    }
    YTKACEPiPCaptionsLog(@"PiP %@ (enabled %d, captions overlays %lu)", active ? @"started" : @"stopped",
                         YTKACEFeatureEnabled(YTKACEPiPCaptionsKey), (unsigned long)YTKACECaptionOverlays.count);
    if (YTKACEPiPActiveCount != 0) {
        if (YTKACEPiPCaptionsTimer != nil) return;
        YTKACEPiPTextLogs = 0;
        YTKACEPiPCaptionsTimer = [NSTimer timerWithTimeInterval:0.2 repeats:YES block:^(__unused NSTimer *timer) {
            YTKACEPiPCaptionsTick();
        }];
        [NSRunLoop.mainRunLoop addTimer:YTKACEPiPCaptionsTimer forMode:NSRunLoopCommonModes];
        YTKACEPiPCaptionsTick();
    } else {
        [YTKACEPiPCaptionsTimer invalidate];
        YTKACEPiPCaptionsTimer = nil;
        YTKACEPiPCaptions.text = nil;
        [YTKACEPiPCaptions removeFromSuperview];
    }
}

#pragma mark - PiP state

// Watches one PiP controller's pictureInPictureActive.
@interface YTKACEPiPActiveObserver : NSObject
@property (nonatomic) BOOL active;
@end

@implementation YTKACEPiPActiveObserver
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    const BOOL active = [change[NSKeyValueChangeNewKey] boolValue];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (active == self.active) return;
        self.active = active;
        YTKACEPiPCaptionsSetActive(active);
    });
}

- (void)dealloc {
    if (_active) {
        dispatch_async(dispatch_get_main_queue(), ^{ YTKACEPiPCaptionsSetActive(NO); });
    }
}
@end

static const void *YTKACEPiPObserverKey = &YTKACEPiPObserverKey;

static void YTKACEWatchPiPController(id controller) {
    if (controller == nil || objc_getAssociatedObject(controller, YTKACEPiPObserverKey) != nil) return;
    YTKACEPiPActiveObserver *observer = [YTKACEPiPActiveObserver new];
    objc_setAssociatedObject(controller, YTKACEPiPObserverKey, observer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [controller addObserver:observer forKeyPath:@"pictureInPictureActive" options:NSKeyValueObservingOptionNew context:NULL];
    YTKACEPiPCaptionsLog(@"watching %@", NSStringFromClass([controller class]));
}

static IMP YTKACEOrigPiPInitPlayerLayer, YTKACEOrigPiPInitContentSource;

static id YTKACEPiPInitPlayerLayer(id self, SEL _cmd, id layer) {
    id controller = ((id (*)(id, SEL, id))YTKACEOrigPiPInitPlayerLayer)(self, _cmd, layer);
    YTKACEWatchPiPController(controller);
    return controller;
}

static id YTKACEPiPInitContentSource(id self, SEL _cmd, id source) {
    id controller = ((id (*)(id, SEL, id))YTKACEOrigPiPInitContentSource)(self, _cmd, source);
    YTKACEWatchPiPController(controller);
    return controller;
}

static IMP YTKACEOrigPiPStart;

static void YTKACEPiPStart(id self, SEL _cmd) {
    YTKACEWatchPiPController(self);
    ((void (*)(id, SEL))YTKACEOrigPiPStart)(self, _cmd);
}

void YTKACEInstallPiPCaptionsHooks(void) {
    YTKACECaptionOverlays = [NSHashTable weakObjectsHashTable];
    YTKACEPiPViews = [NSHashTable weakObjectsHashTable];
    const BOOL playerView = YTKACEInstallInstanceHook(@"AVPictureInPicturePlayerLayerView", @"didMoveToWindow",
                              (IMP)YTKACEPiPViewMoveToWindow0, &YTKACEOrigPiPViewMoveToWindow[0]);
    const BOOL bufferView = YTKACEInstallInstanceHook(@"AVPictureInPictureSampleBufferDisplayLayerView", @"didMoveToWindow",
                              (IMP)YTKACEPiPViewMoveToWindow1, &YTKACEOrigPiPViewMoveToWindow[1]);
    const BOOL start = YTKACEInstallInstanceHook(@"AVPictureInPictureController", @"startPictureInPicture",
                              (IMP)YTKACEPiPStart, &YTKACEOrigPiPStart);
    YTKACEInstallInstanceHook(@"YTVRCaptionOverlayView", @"didMoveToWindow",
                              (IMP)YTKACECaptionOverlayMoveToWindow, &YTKACEOrigCaptionOverlayMoveToWindow);
    YTKACEInstallInstanceHook(@"AVPictureInPictureController", @"initWithPlayerLayer:",
                              (IMP)YTKACEPiPInitPlayerLayer, &YTKACEOrigPiPInitPlayerLayer);
    YTKACEInstallInstanceHook(@"AVPictureInPictureController", @"initWithContentSource:",
                              (IMP)YTKACEPiPInitContentSource, &YTKACEOrigPiPInitContentSource);
    YTKACEPiPCaptionsLog(@"hooks: player view %d, buffer view %d, start %d, iOS %@", playerView, bufferView, start,
                         UIDevice.currentDevice.systemVersion);
}
