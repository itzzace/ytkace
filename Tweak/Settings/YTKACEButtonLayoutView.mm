#import "YTKACEButtonLayoutView.h"
#import <objc/runtime.h>
#import "../Runtime/Preferences.h"
#import "../Runtime/Localization.h"
#import "../UI/OverlayButtonLayout.h"
#import "../UI/Assets.h"
#import "../YTKACE.h"
#import "../Features/Downloads/DownloadCoordinator.h"

// Every player button is a chip: YTKACE's own, which can go in any row, and
// YouTube's, which keep to their own row (top right, the center controls, or
// the fullscreen bar) but can be reordered there. Dropping any chip below the
// player in the Hidden tray hides it.

static NSString *const YTKACEHiddenZone = @"hidden";
// YouTube's fullscreen buttons put in its ⋯ menu.
static NSString *const YTKACEMenuZone = @"menu";  // same as YTKACEOverlayZoneMenu
static NSString *const YTKACECenterZone = @"center";
static const CGFloat YTKACEChipHeight = 32.0;
static const CGFloat YTKACEChipSpacing = 6.0;

static NSString *const YTKACEFullscreenOrderKey = @"YTKACE.Preference.Fullscreen.Order";
static NSString *const YTKACEFullscreenMenuKey = @"YTKACE.Preference.Fullscreen.InMenu";
static NSString *const YTKACEMoreVideosKey = @"YTKACE.Preference.Overlay.MoreVideosHidden";

typedef NS_ENUM(NSInteger, YTKACEItemKind) {
    YTKACEItemOurs,
    YTKACEItemNativeTop,
    YTKACEItemCenter,
    YTKACEItemPill,
    YTKACEItemMore,
    YTKACEItemMenuOnly,  // YouTube's own ⋯ items: in ⋯ or hidden
};

static UIColor *YTKACELayoutSurface(void) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        return YTKACEInterfaceSurfaceColor(traits);
    }];
}

#pragma mark - YouTube's buttons

static NSArray<NSString *> *YTKACEPillDefaultOrder(void) {
    return @[@"Like", @"Dislike", @"Comments", @"Save", @"Share", @"Ask", @"LiveChat", @"Overflow"];
}

static YTKACEItemKind YTKACEKindOf(NSString *identifier);

// The buttons that can go in or out of ⋯: YouTube's fullscreen ones and ours.
static BOOL YTKACEMenuable(NSString *identifier) {
    if (YTKACEKindOf(identifier) == YTKACEItemOurs || YTKACEKindOf(identifier) == YTKACEItemMenuOnly) return YES;
    return [@[@"yt.pill.Like", @"yt.pill.Dislike", @"yt.pill.Comments", @"yt.pill.Save", @"yt.pill.Share", @"yt.pill.Ask",
              @"yt.pill.LiveChat"]
        containsObject:identifier];
}

static NSArray<NSString *> *YTKACEPillOrder(void) {
    NSMutableArray *order = [NSMutableArray array];
    id stored = YTKACEPreferenceObject(YTKACEFullscreenOrderKey);
    for (id key in [stored isKindOfClass:NSArray.class] ? stored : @[]) {
        if ([YTKACEPillDefaultOrder() containsObject:key] && ![order containsObject:key]) [order addObject:key];
    }
    for (NSString *key in YTKACEPillDefaultOrder()) {
        if (![order containsObject:key]) [order addObject:key];
    }
    return order;
}

// id, title, kind and the setting that hides it, for each of YouTube's buttons.
static NSArray<NSDictionary *> *YTKACENativeItems(void) {
    static NSArray *items;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray *list = [NSMutableArray array];
        NSDictionary *topTitles = @{@"autoplay": @"Autoplay Switch", @"cast": @"Cast Button",
                                    @"captions": @"Captions Button", @"gear": @"Settings Button"};
        NSDictionary *topKeys = @{@"autoplay": @"YTKACE.Preference.Overlay.AutoplayHidden",
                                  @"cast": @"YTKACE.Preference.Overlay.CastHidden",
                                  @"captions": @"YTKACE.Preference.Overlay.CaptionsButtonHidden",
                                  @"gear": @"YTKACE.Preference.Overlay.MoreButtonHidden"};
        for (NSString *name in YTKACENativeTopDefaultOrder()) {
            [list addObject:@{@"id": [@"yt." stringByAppendingString:name], @"name": name,
                              @"title": topTitles[name], @"kind": @(YTKACEItemNativeTop), @"key": topKeys[name]}];
        }
        [list addObject:@{@"id": @"yt.previous", @"name": @"previous", @"title": @"Previous/Next",
                          @"kind": @(YTKACEItemCenter), @"key": @"YTKACE.Preference.Overlay.PreviousNextHidden"}];
        [list addObject:@{@"id": @"yt.play", @"name": @"play", @"title": @"Play/Pause",
                          @"kind": @(YTKACEItemCenter), @"key": @"YTKACE.Preference.Overlay.PlayPauseHidden"}];
        [list addObject:@{@"id": @"yt.next", @"name": @"next", @"title": @"Previous/Next",
                          @"kind": @(YTKACEItemCenter), @"key": @"YTKACE.Preference.Overlay.PreviousNextHidden"}];
        NSDictionary *pillTitles = @{@"Overflow": @"⋯ Button", @"LiveChat": @"Live Chat"};
        for (NSString *name in YTKACEPillDefaultOrder()) {
            [list addObject:@{@"id": [@"yt.pill." stringByAppendingString:name], @"name": name,
                              @"title": pillTitles[name] ?: name, @"kind": @(YTKACEItemPill),
                              @"key": [NSString stringWithFormat:@"YTKACE.Preference.Fullscreen.%@Hidden", name]}];
        }
        for (NSString *name in @[@"Thanks", @"Report", @"Remix"]) {
            [list addObject:@{@"id": [@"yt.menu." stringByAppendingString:name], @"name": name, @"title": name,
                              @"kind": @(YTKACEItemMenuOnly),
                              @"key": [NSString stringWithFormat:@"YTKACE.Preference.Fullscreen.%@Hidden", name]}];
        }
        [list addObject:@{@"id": @"yt.more", @"name": @"more", @"title": @"More videos", @"text": @"More videos",
                          @"kind": @(YTKACEItemMore), @"key": YTKACEMoreVideosKey}];
        items = list;
    });
    return items;
}

static NSDictionary *YTKACENativeItem(NSString *identifier) {
    for (NSDictionary *item in YTKACENativeItems()) {
        if ([item[@"id"] isEqualToString:identifier]) return item;
    }
    return nil;
}

static YTKACEItemKind YTKACEKindOf(NSString *identifier) {
    NSDictionary *item = YTKACENativeItem(identifier);
    return item != nil ? (YTKACEItemKind)[item[@"kind"] integerValue] : YTKACEItemOurs;
}

static BOOL YTKACEStoredBool(NSString *key) {
    return key.length != 0 && [NSUserDefaults.standardUserDefaults boolForKey:key];
}

// YouTube's autoplay switch, drawn small: a track and a knob with a pause
// glyph cut out of it.
static UIImage *YTKACEAutoplayImage(void) {
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(28.0, 18.0)];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        UIBezierPath *track = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(1.0, 3.5, 26.0, 11.0) cornerRadius:5.5];
        [[UIColor colorWithWhite:1.0 alpha:0.5] setFill];
        [track fill];
        [UIColor.whiteColor setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(0.0, 0.0, 18.0, 18.0)] fill];
        CGContextSetBlendMode(context.CGContext, kCGBlendModeClear);
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(5.5, 5.0, 2.5, 8.0) cornerRadius:0.8] fill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(10.0, 5.0, 2.5, 8.0) cornerRadius:0.8] fill];
    }];
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

// The images the real player buttons use.
static UIImage *YTKACEChipImage(NSString *identifier) {
    if ([identifier isEqualToString:@"loop"]) return YTKACEAssetImage(@"repeat_24pt_3x_Normal", @"repeat");
    if ([identifier isEqualToString:@"pip"]) return YTKACEAssetImage(@"picture_in_picture_24pt_3x_Normal", @"pip");
    if ([identifier isEqualToString:@"downloads"]) return YTKACEDownloadGlyphImage();
    if ([identifier isEqualToString:@"sleeptimer"]) {
        return YTKACEYouTubeImage(@[@"yt_outline_experimental_sleep_timer_vd_theme_24",
                                    @"yt_outline_experimental_sleep_timer_black_24",
                                    @"yt_outline_sleep_timer_24pt", @"yt_outline_moon_24pt"], @"moon.zzz");
    }
    if ([identifier isEqualToString:@"sponsorblock"]) return [UIImage systemImageNamed:@"shield.lefthalf.filled"];
    // The same symbols the player buttons use.
    if ([identifier isEqualToString:@"mute"]) return [UIImage systemImageNamed:@"speaker.wave.2.fill"];
    if ([identifier isEqualToString:@"share"]) return [UIImage systemImageNamed:@"square.and.arrow.up"];
    if ([identifier isEqualToString:@"copylink"]) return [UIImage systemImageNamed:@"link"];
    if ([identifier isEqualToString:@"transcript"]) return [UIImage systemImageNamed:@"doc.plaintext"];
    if ([identifier isEqualToString:@"yt.autoplay"]) return YTKACEAutoplayImage();
    if ([identifier isEqualToString:@"yt.cast"]) {
        return YTKACEYouTubeImage(@[@"yt_outline_chromecast_24pt", @"ic_cast"], @"airplayvideo");
    }
    if ([identifier isEqualToString:@"yt.captions"]) {
        return YTKACEYouTubeImage(@[@"yt_outline_closed_caption_24pt", @"ic_closed_caption"], @"captions.bubble");
    }
    if ([identifier isEqualToString:@"yt.gear"]) return YTKACEGearImage();
    // YouTube's own outline icons for its bar and ⋯ items, as the player draws them.
    NSDictionary<NSString *, NSArray *> *youtube = @{
        @"yt.pill.Like": @[@"youtube_outline_experimental/thumb_up_24pt", @"youtube_outline/thumb_up_24pt", @"hand.thumbsup"],
        @"yt.pill.Dislike": @[@"youtube_outline_experimental/thumb_down_24pt", @"youtube_outline/thumb_down_24pt", @"hand.thumbsdown"],
        @"yt.pill.Comments": @[@"youtube_outline_experimental/text_bubble_24pt", @"text.bubble"],
        @"yt.pill.Save": @[@"youtube_outline_experimental/bookmark_24pt", @"bookmark"],
        @"yt.pill.Share": @[@"youtube_outline_experimental/share_24pt", @"arrowshape.turn.up.right"],
        @"yt.pill.Ask": @[@"youtube_outline_experimental/spark_24pt", @"youtube_outline/spark_24pt", @"sparkle"],
        @"yt.pill.Overflow": @[@"youtube_outline_experimental/overflow_horizontal_24pt", @"ellipsis"],
        @"yt.pill.LiveChat": @[@"youtube_outline_experimental/live_chat_24pt", @"youtube_outline_experimental/chat_bubbles_24pt",
                               @"youtube_outline/live_chat_24pt", @"bubble.left.and.bubble.right"],
        @"yt.menu.Report": @[@"youtube_outline_experimental/flag_24pt", @"flag"],
        @"yt.menu.Remix": @[@"youtube_outline_experimental/remix_24pt", @"youtube_outline/remix_24pt", @"arrow.triangle.2.circlepath"],
        @"yt.menu.Thanks": @[@"youtube_outline_experimental/dollar_sign_heart_24pt", @"heart"],
    };
    NSArray *names = youtube[identifier];
    if (names.count != 0) {
        return YTKACEYouTubeImage([names subarrayWithRange:NSMakeRange(0, names.count - 1)], names.lastObject);
    }
    NSDictionary *symbols = @{@"yt.previous": @"backward.end.fill", @"yt.play": @"pause.fill",
                              @"yt.next": @"forward.end.fill", @"yt.pill.Like": @"hand.thumbsup",
                              @"yt.pill.Dislike": @"hand.thumbsdown", @"yt.pill.Comments": @"text.bubble",
                              @"yt.pill.Save": @"bookmark", @"yt.pill.Share": @"arrowshape.turn.up.right",
                              @"yt.pill.Ask": @"sparkle", @"yt.pill.Overflow": @"ellipsis",
                              @"yt.pill.LiveChat": @"bubble.left.and.bubble.right",
                              @"yt.menu.Thanks": @"heart", @"yt.menu.Report": @"flag",
                              @"yt.menu.Remix": @"arrow.triangle.2.circlepath"};
    NSString *symbol = symbols[identifier];
    return symbol != nil ? [UIImage systemImageNamed:symbol] : nil;
}

static UIImageView *YTKACEChipImageView(UIImage *image) {
    UIImageView *view = [[UIImageView alloc] initWithImage:
        [[image imageByApplyingSymbolConfiguration:
            [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightMedium]] ?: image
            imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
    view.contentMode = UIViewContentModeScaleAspectFit;
    return view;
}

static BOOL YTKACESpeedChipIsMenu(void) {
    return [YTKACEPreferenceObject(@"YTKACE.Preference.Player.SpeedButtonStyle") integerValue] == 1;
}

#pragma mark - Chip

@interface YTKACELayoutChip : UIView
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, copy) NSString *title;
@property(nonatomic, assign) YTKACEItemKind kind;
@property(nonatomic, strong) UIImageView *icon;
@property(nonatomic, strong) UILabel *label;
@property(nonatomic, strong) UIImageView *minus;
@property(nonatomic, strong) UIImageView *plus;
@property(nonatomic, assign) BOOL inTray;
// In the left column speed stands up: + 1x - from the top.
@property(nonatomic, assign) BOOL vertical;
- (void)refreshContent;
- (CGFloat)chipWidth;
- (CGSize)chipSizeVertical:(BOOL)vertical;
@end

@implementation YTKACELayoutChip

- (instancetype)initWithButton:(NSDictionary *)button {
    self = [super initWithFrame:CGRectZero];
    if (self == nil) return nil;
    self.identifier = button[@"id"];
    self.kind = YTKACEKindOf(self.identifier);
    self.title = (self.kind == YTKACEItemOurs || self.kind == YTKACEItemMenuOnly)
        ? YTKACEOverlayButtonName(self.identifier, YTKACELocalized(button[@"title"])) : YTKACELocalized(button[@"title"]);
    self.layer.cornerRadius = YTKACEChipHeight * 0.5;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.isAccessibilityElement = YES;
    self.accessibilityLabel = self.title;
    NSString *text = button[@"text"];
    UIImage *image = YTKACEChipImage(self.identifier);
    if ([self.identifier isEqualToString:@"speed"]) {
        self.label = [UILabel new];
        self.label.text = @"1x";
        self.minus = YTKACEChipImageView(YTKACESpeedButtonImage(NO));
        self.plus = YTKACEChipImageView(YTKACESpeedButtonImage(YES));
        [self addSubview:self.minus];
        [self addSubview:self.plus];
    } else if (text.length != 0 || image == nil) {
        self.label = [UILabel new];
        self.label.text = YTKACELocalized(text.length != 0 ? text : self.title);
    } else {
        self.icon = YTKACEChipImageView(image);
        [self addSubview:self.icon];
    }
    self.label.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    self.label.textAlignment = NSTextAlignmentCenter;
    if (self.label != nil) [self addSubview:self.label];
    [self refreshContent];
    [self applyStyle];
    return self;
}

// The speed button is one "1x" button, or minus, speed and plus.
- (void)refreshContent {
    const BOOL split = self.minus != nil && !YTKACESpeedChipIsMenu();
    self.minus.hidden = !split;
    self.plus.hidden = !split;
    [self setNeedsLayout];
}

- (CGFloat)labelWidth {
    return ceil([self.label sizeThatFits:CGSizeZero].width);
}

- (CGFloat)chipWidth {
    if (self.minus != nil && !self.minus.hidden) return 18.0 * 2.0 + [self labelWidth] + 12.0 * 2.0 + 16.0;
    if (self.label != nil) return MAX(YTKACEChipHeight, [self labelWidth] + 18.0);
    return YTKACEChipHeight;
}

- (CGSize)chipSizeVertical:(BOOL)vertical {
    if (vertical && self.minus != nil && !self.minus.hidden) {
        return CGSizeMake(MAX(YTKACEChipHeight, [self labelWidth] + 14.0), 8.0 + 18.0 * 3.0 + 4.0 * 2.0 + 8.0);
    }
    return CGSizeMake([self chipWidth], YTKACEChipHeight);
}

- (void)setVertical:(BOOL)vertical {
    if (_vertical == vertical) return;
    _vertical = vertical;
    [self setNeedsLayout];
}

- (void)setInTray:(BOOL)inTray {
    if (_inTray == inTray) return;
    _inTray = inTray;
    [UIView animateWithDuration:0.2 animations:^{ [self applyStyle]; }];
}

// White on the dark player; normal colors in the tray below it. YouTube's
// buttons get a thin outline so they read as YouTube's, not YTKACE's.
- (void)applyStyle {
    UIColor *tint = self.inTray ? UIColor.labelColor : UIColor.whiteColor;
    const BOOL youtube = self.kind != YTKACEItemOurs;
    if (self.inTray) {
        self.backgroundColor = [UIColor.labelColor colorWithAlphaComponent:0.08];
    } else {
        self.backgroundColor = [UIColor colorWithWhite:1.0 alpha:youtube ? 0.07 : 0.16];
    }
    self.layer.borderWidth = youtube ? 1.0 : 0.0;
    self.layer.borderColor = (self.inTray ? [UIColor.labelColor colorWithAlphaComponent:0.18]
                                          : [UIColor colorWithWhite:1.0 alpha:0.22]).CGColor;
    self.icon.tintColor = tint;
    self.minus.tintColor = tint;
    self.plus.tintColor = tint;
    self.label.textColor = tint;
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    [self applyStyle];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    const CGRect bounds = self.bounds;
    self.icon.frame = CGRectInset(bounds, 7.0, 7.0);
    if (self.minus != nil && !self.minus.hidden && self.vertical) {
        const CGFloat size = 18.0, x = (CGRectGetWidth(bounds) - size) * 0.5;
        self.plus.frame = CGRectMake(x, 8.0, size, size);
        self.minus.frame = CGRectMake(x, CGRectGetHeight(bounds) - 8.0 - size, size, size);
        self.label.frame = CGRectMake(0.0, 8.0 + size, CGRectGetWidth(bounds), CGRectGetHeight(bounds) - 2.0 * (8.0 + size));
    } else if (self.minus != nil && !self.minus.hidden) {
        const CGFloat size = 18.0, y = (CGRectGetHeight(bounds) - size) * 0.5;
        self.minus.frame = CGRectMake(8.0, y, size, size);
        self.plus.frame = CGRectMake(CGRectGetWidth(bounds) - 8.0 - size, y, size, size);
        self.label.frame = CGRectMake(8.0 + size, 0.0, CGRectGetWidth(bounds) - 2.0 * (8.0 + size), CGRectGetHeight(bounds));
    } else {
        self.label.frame = bounds;
    }
}

@end

#pragma mark - Editor

@interface YTKACEButtonLayoutView () <UIGestureRecognizerDelegate>
@property(nonatomic, strong) UIButton *resetButton;
@property(nonatomic, assign) BOOL saving;
@property(nonatomic, strong) UILabel *hintLabel;
@property(nonatomic, strong) UIView *playerView;
@property(nonatomic, strong) UILabel *fullscreenLabel;
@property(nonatomic, strong) UIView *fullscreenView;
@property(nonatomic, strong) UIView *pillBackground;
@property(nonatomic, strong) UIView *menuView;
@property(nonatomic, strong) UILabel *menuLabel;
@property(nonatomic, strong) UILabel *menuEmptyLabel;
@property(nonatomic, strong) UIView *trayView;
@property(nonatomic, strong) UILabel *trayLabel;
@property(nonatomic, strong) UILabel *trayEmptyLabel;
@property(nonatomic, strong) UIView *zoneHighlight;
@property(nonatomic, strong) NSMutableDictionary<NSString *, UIView *> *nativeMarks;
@property(nonatomic, strong) NSMutableDictionary<NSString *, YTKACELayoutChip *> *chips;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *zones;
@property(nonatomic, strong) YTKACELayoutChip *dragging;
@property(nonatomic, assign) CGPoint dragOffset;
@property(nonatomic, copy) NSString *targetZone;
@property(nonatomic, assign) NSUInteger targetIndex;
@property(nonatomic, strong) UISelectionFeedbackGenerator *selectionFeedback;
@end

@implementation YTKACEButtonLayoutView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self == nil) return nil;
    self.selectionFeedback = [UISelectionFeedbackGenerator new];

    self.hintLabel = [UILabel new];
    self.hintLabel.numberOfLines = 0;
    self.hintLabel.textAlignment = NSTextAlignmentCenter;
    self.hintLabel.font = [UIFont systemFontOfSize:14.0];
    self.hintLabel.textColor = UIColor.secondaryLabelColor;
    [self addSubview:self.hintLabel];

    self.playerView = [self darkPanel];
    [self addSubview:self.playerView];
    [self buildPlayerMock];

    self.fullscreenLabel = [UILabel new];
    self.fullscreenLabel.text = YTKACELocalized(@"Fullscreen bar");
    self.fullscreenLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    self.fullscreenLabel.textColor = UIColor.secondaryLabelColor;
    [self addSubview:self.fullscreenLabel];
    self.fullscreenView = [self darkPanel];
    [self addSubview:self.fullscreenView];
    self.pillBackground = [UIView new];
    self.pillBackground.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.1];
    self.pillBackground.layer.cornerCurve = kCACornerCurveContinuous;
    self.pillBackground.userInteractionEnabled = NO;
    [self.fullscreenView addSubview:self.pillBackground];

    self.zoneHighlight = [UIView new];
    self.zoneHighlight.layer.cornerRadius = (YTKACEChipHeight + 8.0) * 0.5;
    self.zoneHighlight.layer.borderWidth = 1.5;
    self.zoneHighlight.alpha = 0.0;
    self.zoneHighlight.userInteractionEnabled = NO;
    [self addSubview:self.zoneHighlight];

    self.menuView = [UIView new];
    self.menuView.backgroundColor = YTKACELayoutSurface();
    self.menuView.layer.cornerRadius = 14.0;
    self.menuView.layer.cornerCurve = kCACornerCurveContinuous;
    self.menuView.layer.borderWidth = 1.0;
    self.menuView.layer.borderColor = [self trayBorderColor].CGColor;
    [self addSubview:self.menuView];
    self.menuLabel = [UILabel new];
    self.menuLabel.text = YTKACELocalized(@"In ⋯ Menu");
    self.menuLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    self.menuLabel.textColor = UIColor.secondaryLabelColor;
    [self.menuView addSubview:self.menuLabel];
    self.menuEmptyLabel = [UILabel new];
    self.menuEmptyLabel.text = YTKACELocalized(@"Drop a button here to put it in ⋯.");
    self.menuEmptyLabel.font = [UIFont systemFontOfSize:14.0];
    self.menuEmptyLabel.textColor = UIColor.tertiaryLabelColor;
    self.menuEmptyLabel.textAlignment = NSTextAlignmentCenter;
    self.menuEmptyLabel.adjustsFontSizeToFitWidth = YES;
    [self.menuView addSubview:self.menuEmptyLabel];

    self.trayView = [UIView new];
    self.trayView.backgroundColor = YTKACELayoutSurface();
    self.trayView.layer.cornerRadius = 14.0;
    self.trayView.layer.cornerCurve = kCACornerCurveContinuous;
    self.trayView.layer.borderWidth = 1.0;
    self.trayView.layer.borderColor = [self trayBorderColor].CGColor;
    [self addSubview:self.trayView];
    self.trayLabel = [UILabel new];
    self.trayLabel.text = YTKACELocalized(@"Hidden");
    self.trayLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    self.trayLabel.textColor = UIColor.secondaryLabelColor;
    [self.trayView addSubview:self.trayLabel];
    self.trayEmptyLabel = [UILabel new];
    self.trayEmptyLabel.text = YTKACELocalized(@"Drop a button here to hide it.");
    self.trayEmptyLabel.font = [UIFont systemFontOfSize:14.0];
    self.trayEmptyLabel.textColor = UIColor.tertiaryLabelColor;
    self.trayEmptyLabel.textAlignment = NSTextAlignmentCenter;
    [self.trayView addSubview:self.trayEmptyLabel];
    self.resetButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.resetButton setTitle:YTKACELocalized(@"Reset") forState:UIControlStateNormal];
    self.resetButton.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    self.resetButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
    [self.resetButton addTarget:self action:@selector(resetLayout) forControlEvents:UIControlEventTouchUpInside];
    [self.trayView addSubview:self.resetButton];

    self.chips = [NSMutableDictionary dictionary];
    NSMutableArray *buttons = [YTKACEOverlayButtonCatalog() mutableCopy];
    [buttons addObjectsFromArray:YTKACENativeItems()];
    for (NSDictionary *button in buttons) {
        YTKACELayoutChip *chip = [[YTKACELayoutChip alloc] initWithButton:button];
        UILongPressGestureRecognizer *press =
            [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleDrag:)];
        press.minimumPressDuration = 0.15;
        press.allowableMovement = CGFLOAT_MAX;
        [chip addGestureRecognizer:press];
        // A quick tap on one of ours renames it (its name shows in the ⋯ menu).
        if (chip.kind == YTKACEItemOurs || chip.kind == YTKACEItemMenuOnly) {
            UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(renameChip:)];
            [tap requireGestureRecognizerToFail:press];
            [chip addGestureRecognizer:tap];
        }
        self.chips[chip.identifier] = chip;
        [self addSubview:chip];
    }
    [self setHint:nil];
    [self loadModel];
    // the toggles on the same page can change buttons too
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(preferencesChanged)
                                               name:YTKACEPreferencesDidChangeNotification object:nil];
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (UIView *)darkPanel {
    UIView *panel = [UIView new];
    panel.backgroundColor = [UIColor colorWithWhite:0.06 alpha:1.0];
    panel.layer.cornerRadius = 14.0;
    panel.layer.cornerCurve = kCACornerCurveContinuous;
    panel.clipsToBounds = YES;
    panel.layer.borderWidth = 1.0;
    panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.14].CGColor;
    return panel;
}

- (void)preferencesChanged {
    if (self.dragging != nil || self.saving) return;
    NSDictionary *before = [self.zones copy];
    const CGFloat height = [self heightForWidth:CGRectGetWidth(self.bounds)];
    YTKACELayoutChip *speed = self.chips[@"speed"];
    const CGFloat speedWidth = [speed chipWidth];
    [speed refreshContent];
    [self loadModel];
    if ([before isEqualToDictionary:self.zones] && [speed chipWidth] == speedWidth) return;
    [self animateToModel];
    // only resize the row; the toggle that changed is already right
    if (self.heightHandler != nil && [self heightForWidth:CGRectGetWidth(self.bounds)] != height) {
        self.heightHandler();
    }
}

#pragma mark - Model

- (NSArray<NSString *> *)playerZones {
    return @[YTKACEOverlayZoneTop, YTKACEOverlayZoneBelow, YTKACECenterZone, YTKACEOverlayZoneBottom];
}

- (NSArray<NSString *> *)allZones {
    return @[YTKACEOverlayZoneTop, YTKACEOverlayZoneBelow, YTKACECenterZone, YTKACEOverlayZoneBottom,
             YTKACEOverlayZoneLeft, YTKACEOverlayZoneFullscreen, YTKACEMenuZone, YTKACEHiddenZone];
}

- (void)loadModel {
    self.zones = [NSMutableDictionary dictionary];
    NSMutableArray *hiddenOurs = [NSMutableArray array];
    for (NSString *zone in YTKACEOverlayZones()) {
        NSMutableArray *ids = [NSMutableArray array];
        for (NSString *identifier in YTKACEOverlayZoneOrder(zone)) {
            [YTKACEOverlayButtonEnabled(identifier) ? ids : hiddenOurs addObject:identifier];
        }
        self.zones[zone] = ids;
    }
    NSMutableArray *hidden = [NSMutableArray array];
    for (NSDictionary *button in YTKACEOverlayButtonCatalog()) {
        if ([hiddenOurs containsObject:button[@"id"]]) [hidden addObject:button[@"id"]];
    }
    // The top row: ours the saved order doesn't name, then the saved order of
    // YouTube's buttons and ours.
    NSArray *oursTop = self.zones[YTKACEOverlayZoneTop] ?: @[];
    NSArray *storedTop = YTKACETopRowOrder();
    NSMutableArray *top = [NSMutableArray array];
    for (NSString *identifier in oursTop) {
        if (![storedTop containsObject:identifier]) [top addObject:identifier];
    }
    NSMutableArray *topNames = [storedTop mutableCopy];
    [topNames addObjectsFromArray:YTKACENativeTopOrder()];
    for (NSString *name in topNames) {
        NSString *identifier = nil;
        if ([YTKACENativeTopDefaultOrder() containsObject:name]) {
            identifier = [@"yt." stringByAppendingString:name];
            if (YTKACEStoredBool(YTKACENativeItem(identifier)[@"key"])) continue;
        } else if ([oursTop containsObject:name]) {
            identifier = name;
        }
        if (identifier != nil && ![top containsObject:identifier]) [top addObject:identifier];
    }
    self.zones[YTKACEOverlayZoneTop] = top;
    self.zones[YTKACECenterZone] = [NSMutableArray array];
    for (NSString *identifier in @[@"yt.previous", @"yt.play", @"yt.next"]) {
        if (!YTKACEStoredBool(YTKACENativeItem(identifier)[@"key"])) [self.zones[YTKACECenterZone] addObject:identifier];
    }
    // The fullscreen bar: YouTube's pill buttons and ours in the saved order,
    // then More videos.
    NSArray *ours = self.zones[YTKACEOverlayZoneFullscreen] ?: @[];
    NSArray *oursMenu = [self.zones[YTKACEMenuZone] copy] ?: @[];
    NSMutableArray *bar = [NSMutableArray array];
    id stored = YTKACEPreferenceObject(YTKACEFullscreenOrderKey);
    NSMutableArray *names = [NSMutableArray arrayWithArray:[stored isKindOfClass:NSArray.class] ? stored : @[]];
    // Buttons newer than the saved order (Live Chat) go just before ⋯, where the player puts them.
    for (NSString *name in YTKACEPillOrder()) {
        if ([names containsObject:name]) continue;
        NSUInteger overflow = [names indexOfObject:@"Overflow"];
        if (overflow != NSNotFound && ![name isEqualToString:@"Overflow"]) [names insertObject:name atIndex:overflow];
        else [names addObject:name];
    }
    [names addObjectsFromArray:ours];
    for (id name in names) {
        if (![name isKindOfClass:NSString.class]) continue;
        NSString *identifier = nil;
        if ([YTKACEPillDefaultOrder() containsObject:name]) {
            identifier = [@"yt.pill." stringByAppendingString:name];
            if (YTKACEStoredBool(YTKACENativeItem(identifier)[@"key"])) continue;
        } else if ([ours containsObject:name]) {
            identifier = name;
        }
        if (identifier != nil && ![bar containsObject:identifier]) [bar addObject:identifier];
    }
    // YouTube's own ⋯ items, then its buttons put in ⋯.
    NSMutableArray *menu = [NSMutableArray array];
    for (NSString *identifier in @[@"yt.menu.Thanks", @"yt.menu.Report", @"yt.menu.Remix"]) {
        if (!YTKACEStoredBool(YTKACENativeItem(identifier)[@"key"])) [menu addObject:identifier];
    }
    id storedMenu = YTKACEPreferenceObject(YTKACEFullscreenMenuKey);
    for (id name in [storedMenu isKindOfClass:NSArray.class] ? storedMenu : @[]) {
        if (![name isKindOfClass:NSString.class]) continue;
        NSString *identifier = [@"yt.pill." stringByAppendingString:name];
        if (YTKACEMenuable(identifier) && [bar containsObject:identifier]) {
            [bar removeObject:identifier];
            [menu addObject:identifier];
        }
    }
    // Then ours placed in ⋯.
    [menu addObjectsFromArray:oursMenu];
    self.zones[YTKACEMenuZone] = menu;
    if (!YTKACEStoredBool(YTKACEMoreVideosKey)) [bar addObject:@"yt.more"];
    self.zones[YTKACEOverlayZoneFullscreen] = bar;
    for (NSDictionary *item in YTKACENativeItems()) {
        if (YTKACEStoredBool(item[@"key"])) [hidden addObject:item[@"id"]];
    }
    self.zones[YTKACEHiddenZone] = hidden;
}

// Which rows a chip may go in.
- (BOOL)kind:(YTKACEItemKind)kind allowsZone:(NSString *)zone {
    if ([zone isEqualToString:YTKACEHiddenZone]) return YES;
    switch (kind) {
        case YTKACEItemOurs:
            return ![zone isEqualToString:YTKACECenterZone];
        case YTKACEItemNativeTop:
            return [zone isEqualToString:YTKACEOverlayZoneTop];
        case YTKACEItemCenter:
            return [zone isEqualToString:YTKACECenterZone];
        case YTKACEItemPill:
            return [zone isEqualToString:YTKACEOverlayZoneFullscreen] || [zone isEqualToString:YTKACEMenuZone];
        case YTKACEItemMore:
            return [zone isEqualToString:YTKACEOverlayZoneFullscreen];
        case YTKACEItemMenuOnly:
            return [zone isEqualToString:YTKACEMenuZone];
    }
    return NO;
}

- (NSString *)homeZoneForKind:(YTKACEItemKind)kind {
    switch (kind) {
        case YTKACEItemNativeTop: return YTKACEOverlayZoneTop;
        case YTKACEItemCenter: return YTKACECenterZone;
        case YTKACEItemPill:
        case YTKACEItemMore: return YTKACEOverlayZoneFullscreen;
        case YTKACEItemMenuOnly: return YTKACEMenuZone;
        case YTKACEItemOurs: return YTKACEOverlayZoneBelow;
    }
    return YTKACEOverlayZoneBelow;
}

// Keeps More videos last in the fullscreen bar and the center controls in
// their fixed order.
- (NSUInteger)clampIndex:(NSUInteger)index zone:(NSString *)zone kind:(YTKACEItemKind)kind identifier:(NSString *)identifier {
    NSArray<NSString *> *ids = self.zones[zone];
    NSUInteger ours = 0, pill = 0;
    for (NSString *other in ids) {
        const YTKACEItemKind otherKind = YTKACEKindOf(other);
        if (otherKind == YTKACEItemOurs) ours++;
        else if (otherKind == YTKACEItemPill) pill++;
    }
    index = MIN(index, ids.count);
    if ([zone isEqualToString:YTKACEOverlayZoneFullscreen]) {
        if (kind == YTKACEItemMore) return ids.count;
        index = MIN(index, pill + ours);
        return index;
    }
    if ([zone isEqualToString:YTKACECenterZone]) {
        NSArray *canonical = @[@"yt.previous", @"yt.play", @"yt.next"];
        const NSUInteger rank = [canonical indexOfObject:identifier];
        NSUInteger position = 0;
        for (NSString *other in ids) {
            if ([canonical indexOfObject:other] < rank) position++;
        }
        return position;
    }
    return index;
}

#pragma mark - Player mock

- (UIView *)markWithImage:(UIImage *)image {
    UIImageView *view = YTKACEChipImageView(image);
    view.tintColor = [UIColor colorWithWhite:1.0 alpha:0.5];
    return view;
}

// Stand-ins for the parts of the player that don't move.
- (void)buildPlayerMock {
    self.nativeMarks = [NSMutableDictionary dictionary];
    self.nativeMarks[@"fullscreen"] = [self markWithImage:YTKACEYouTubeImage(@[@"ic_fullscreen"], @"arrow.up.left.and.arrow.down.right")];
    UIView *title = [UIView new];
    title.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    title.layer.cornerRadius = 4.0;
    self.nativeMarks[@"title"] = title;
    UIView *track = [UIView new];
    track.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.25];
    self.nativeMarks[@"track"] = track;
    UIView *played = [UIView new];
    played.backgroundColor = UIColor.systemRedColor;
    self.nativeMarks[@"played"] = played;
    UILabel *time = [UILabel new];
    time.text = @"4:20 / 10:35";
    time.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightMedium];
    time.textColor = [UIColor colorWithWhite:1.0 alpha:0.45];
    self.nativeMarks[@"time"] = time;
    for (UIView *mark in self.nativeMarks.allValues) [self.playerView addSubview:mark];
}

- (CGFloat)rowCenterY:(NSString *)zone {
    const CGFloat height = CGRectGetHeight(self.playerView.bounds);
    if ([zone isEqualToString:YTKACEOverlayZoneTop]) return 24.0;
    if ([zone isEqualToString:YTKACEOverlayZoneBelow]) return 62.0;
    if ([zone isEqualToString:YTKACECenterZone]) return round(height * 0.5) + 6.0;
    return height - 34.0;
}

// Right edge of each row, in player coordinates.
- (CGFloat)rowRight:(NSString *)zone {
    if ([zone isEqualToString:YTKACEOverlayZoneBottom]) return CGRectGetMinX(self.nativeMarks[@"fullscreen"].frame) - 6.0;
    return CGRectGetWidth(self.playerView.bounds) - 10.0;
}

- (void)layoutPlayerMock {
    const CGFloat width = CGRectGetWidth(self.playerView.bounds);
    const CGFloat height = CGRectGetHeight(self.playerView.bounds);
    const CGFloat topY = [self rowCenterY:YTKACEOverlayZoneTop];
    const CGFloat bottomY = [self rowCenterY:YTKACEOverlayZoneBottom];
    const CGFloat titleWidth = MIN(90.0, width * 0.2);
    // The title sits across from the top row: on the right when a right-to-left language mirrors it.
    const BOOL mirrored = [self mirrorsZone:YTKACEOverlayZoneTop];
    self.nativeMarks[@"title"].frame = CGRectMake(mirrored ? width - 14.0 - titleWidth : 14.0, topY - 5.0, titleWidth, 10.0);
    self.nativeMarks[@"fullscreen"].frame = CGRectMake(width - 12.0 - 23.0, bottomY - 10.0, 20.0, 20.0);
    self.nativeMarks[@"time"].frame = CGRectMake(14.0, bottomY - 8.0, 90.0, 16.0);
    self.nativeMarks[@"track"].frame = CGRectMake(14.0, height - 11.0, width - 28.0, 3.0);
    self.nativeMarks[@"played"].frame = CGRectMake(14.0, height - 11.0, (width - 28.0) * 0.4, 3.0);
}

#pragma mark - Layout

- (void)setHint:(NSString *)title {
    self.hintLabel.text = title ?: YTKACELocalized(@"Hold and drag a button to move or hide it. Tap a YTKACE button to rename it.");
    self.hintLabel.font = title != nil ? [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold]
                                       : [UIFont systemFontOfSize:14.0];
    self.hintLabel.textColor = title != nil ? UIColor.labelColor : UIColor.secondaryLabelColor;
}

- (CGFloat)playerWidthForWidth:(CGFloat)width {
    return MIN(560.0, width - 32.0);
}

- (CGFloat)playerHeightForWidth:(CGFloat)inner {
    return MAX(220.0, round(inner * 9.0 / 16.0));
}

// Room for every chip in the bar plus a drag gap, so it doesn't change
// height while dragging.
- (CGFloat)fullscreenHeightForWidth:(CGFloat)width {
    // The bar shrinks to fit a dragged button too, so its height is just its
    // own lines (with the dragged button when it's headed here).
    NSMutableArray *ids = [NSMutableArray arrayWithArray:self.zones[YTKACEOverlayZoneFullscreen] ?: @[]];
    if (self.dragging != nil && [self.targetZone isEqualToString:YTKACEOverlayZoneFullscreen]) {
        [ids insertObject:self.dragging.identifier atIndex:MIN(self.targetIndex, ids.count)];
    }
    CGFloat bottom = 10.0 + YTKACEChipHeight;
    for (NSValue *frame in [self barFrames:ids gap:NSNotFound gapWidth:0.0 width:width top:10.0]) {
        bottom = MAX(bottom, CGRectGetMaxY(frame.CGRectValue));
    }
    return bottom + 10.0;
}

- (CGFloat)heightForWidth:(CGFloat)width {
    const CGFloat inner = [self playerWidthForWidth:width];
    return 44.0 + [self playerHeightForWidth:inner] + 12.0 + 18.0 + 6.0 + [self fullscreenHeightForWidth:inner] +
        10.0 + [self menuHeightForWidth:inner] + 16.0 + [self trayHeightForWidth:inner] + 12.0;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    const CGFloat width = [self playerWidthForWidth:CGRectGetWidth(self.bounds)];
    const CGFloat left = round((CGRectGetWidth(self.bounds) - width) * 0.5);
    self.hintLabel.frame = CGRectMake(left, 2.0, width, 40.0);
    self.playerView.frame = CGRectMake(left, 44.0, width, [self playerHeightForWidth:width]);
    [self layoutPlayerMock];
    self.fullscreenLabel.frame = CGRectMake(left + 4.0, CGRectGetMaxY(self.playerView.frame) + 12.0, width - 8.0, 18.0);
    self.fullscreenView.frame = CGRectMake(left, CGRectGetMaxY(self.fullscreenLabel.frame) + 6.0, width,
                                           [self fullscreenHeightForWidth:width]);
    self.menuView.frame = CGRectMake(left, CGRectGetMaxY(self.fullscreenView.frame) + 10.0, width,
                                     [self menuHeightForWidth:width]);
    self.menuLabel.frame = CGRectMake(16.0, 10.0, width - 32.0, 18.0);
    self.menuEmptyLabel.frame = CGRectMake(16.0, 34.0, width - 32.0, YTKACEChipHeight);
    const CGFloat trayHeight = [self trayHeightForWidth:width];
    self.trayView.frame = CGRectMake(left, CGRectGetMaxY(self.menuView.frame) + 16.0, width, trayHeight);
    self.trayLabel.frame = CGRectMake(16.0, 10.0, width - 120.0, 18.0);
    self.resetButton.frame = CGRectMake(width - 96.0, 5.0, 80.0, 28.0);
    self.trayEmptyLabel.frame = CGRectMake(16.0, 34.0, width - 32.0, YTKACEChipHeight);
    if (self.dragging == nil) [self layoutChipsAnimated:NO];
}

- (UIScrollView *)enclosingScrollView {
    for (UIView *view = self.superview; view != nil; view = view.superview) {
        if ([view isKindOfClass:UIScrollView.class]) return (UIScrollView *)view;
    }
    return nil;
}

- (CGFloat)menuHeightForWidth:(CGFloat)width {
    NSArray *frames = [self flowFrames:self.zones[YTKACEMenuZone] ?: @[] gap:NSNotFound gapWidth:0.0
                                 width:width top:34.0];
    CGFloat bottom = 34.0 + YTKACEChipHeight;
    for (NSValue *frame in frames) bottom = MAX(bottom, CGRectGetMaxY(frame.CGRectValue));
    return bottom + 14.0;
}

- (CGFloat)trayHeightForWidth:(CGFloat)width {
    NSArray *frames = [self flowFrames:self.zones[YTKACEHiddenZone] ?: @[] gap:NSNotFound gapWidth:0.0
                                 width:width top:34.0];
    CGFloat bottom = 34.0 + YTKACEChipHeight;
    for (NSValue *frame in frames) bottom = MAX(bottom, CGRectGetMaxY(frame.CGRectValue));
    return bottom + 14.0;
}

- (CGFloat)widthOf:(NSString *)identifier {
    return [self.chips[identifier] chipWidth];
}

// Right-aligned (or centered) row frames in view coordinates, with an optional gap.
- (NSArray<NSValue *> *)rowFrames:(NSArray<NSString *> *)ids zone:(NSString *)zone
                              gap:(NSUInteger)gap gapWidth:(CGFloat)gapWidth {
    NSMutableArray<NSNumber *> *widths = [NSMutableArray array];
    for (NSString *identifier in ids) [widths addObject:@([self widthOf:identifier])];
    CGFloat total = 0.0;
    for (NSNumber *value in widths) total += value.doubleValue + YTKACEChipSpacing;
    if (gap != NSNotFound) total += gapWidth + YTKACEChipSpacing;
    total = MAX(0.0, total - YTKACEChipSpacing);
    CGFloat x = [zone isEqualToString:YTKACECenterZone]
        ? round((CGRectGetWidth(self.playerView.bounds) - total) * 0.5)
        : MAX(10.0, [self rowRight:zone] - total);
    const CGFloat y = [self rowCenterY:zone] - YTKACEChipHeight * 0.5;
    NSMutableArray *frames = [NSMutableArray array];
    for (NSUInteger index = 0; index < widths.count; index++) {
        if (index == gap) x += gapWidth + YTKACEChipSpacing;
        CGRect frame = CGRectMake(x, y, widths[index].doubleValue, YTKACEChipHeight);
        [frames addObject:[NSValue valueWithCGRect:[self.playerView convertRect:frame toView:self]]];
        x += widths[index].doubleValue + YTKACEChipSpacing;
    }
    return frames;
}

// Left-aligned, wrapping frames in the coordinates of a panel.
- (NSArray<NSValue *> *)flowFrames:(NSArray<NSString *> *)ids gap:(NSUInteger)gap
                          gapWidth:(CGFloat)gapWidth width:(CGFloat)width top:(CGFloat)top {
    NSMutableArray *frames = [NSMutableArray array];
    const CGFloat start = 14.0;
    CGFloat x = start, y = top;
    const CGFloat limit = width - 14.0;
    for (NSUInteger index = 0; index <= ids.count; index++) {
        if (index == gap) {
            if (x + gapWidth > limit) { x = start; y += YTKACEChipHeight + 8.0; }
            x += gapWidth + 8.0;
        }
        if (index == ids.count) break;
        const CGFloat chipWidth = [self widthOf:ids[index]];
        if (x + chipWidth > limit) { x = start; y += YTKACEChipHeight + 8.0; }
        [frames addObject:[NSValue valueWithCGRect:CGRectMake(x, y, chipWidth, YTKACEChipHeight)]];
        x += chipWidth + 8.0;
    }
    return frames;
}

// The fullscreen bar: YouTube's pill buttons sit close together like the
// real bar, More videos a little apart. On a narrow screen the whole bar
// shrinks (to 70% at most) to stay on one line, like the real one.
- (CGFloat)barScaleForWidth:(CGFloat)width {
    NSMutableArray<NSString *> *ids = [NSMutableArray arrayWithArray:self.zones[YTKACEOverlayZoneFullscreen] ?: @[]];
    if (self.dragging != nil && [self.targetZone isEqualToString:YTKACEOverlayZoneFullscreen] &&
        ![ids containsObject:self.dragging.identifier]) [ids addObject:self.dragging.identifier];
    // The 10pt side margins don't shrink.
    CGFloat natural = 0.0;
    for (NSUInteger index = 0; index < ids.count; index++) {
        natural += [self widthOf:ids[index]];
        if (index + 1 < ids.count) natural += [ids[index + 1] isEqualToString:@"yt.more"] ? 13.0 : 3.0;
    }
    return MIN(1.0, MAX(0.7, floor((width - 21.0) / MAX(1.0, natural) * 100.0) / 100.0));
}

- (NSArray<NSValue *> *)barFrames:(NSArray<NSString *> *)ids gap:(NSUInteger)gap
                         gapWidth:(CGFloat)gapWidth width:(CGFloat)width top:(CGFloat)top {
    const CGFloat scale = [self barScaleForWidth:width];
    const CGFloat height = YTKACEChipHeight * scale;
    NSMutableArray *frames = [NSMutableArray array];
    const CGFloat start = 10.0;
    const CGFloat limit = width - 10.0;
    CGFloat x = start, y = top + (YTKACEChipHeight - height) * 0.5;
    for (NSUInteger index = 0; index <= ids.count; index++) {
        NSString *next = index < ids.count ? ids[index] : nil;
        const CGFloat spacing = ([next isEqualToString:@"yt.more"] ? 8.0 : 3.0) * scale;
        if (index == gap) {
            if (x + gapWidth * scale > limit) { x = start; y += height + 8.0; }
            x += gapWidth * scale + spacing;
        }
        if (next == nil) break;
        const CGFloat chipWidth = [self widthOf:next] * scale;
        if (x > start && [next isEqualToString:@"yt.more"]) x += 5.0 * scale;
        if (x + chipWidth > limit + 0.5) { x = start; y += height + 8.0; }
        [frames addObject:[NSValue valueWithCGRect:CGRectMake(x, y, chipWidth, height)]];
        const CGFloat after = index + 1 < ids.count && [ids[index + 1] isEqualToString:@"yt.more"] ? 8.0 : 3.0;
        x += chipWidth + after * scale;
    }
    return frames;
}

// The left column's room in player coordinates: between the top row and the
// time, centered on the play button.
- (CGFloat)leftTop { return 44.0; }
- (CGFloat)leftBottom { return CGRectGetHeight(self.playerView.bounds) - 54.0; }

// Top to bottom down the player's left edge, wrapping to a new column.
- (NSArray<NSValue *> *)leftFrames:(NSArray<NSString *> *)ids gap:(NSUInteger)gap {
    NSMutableArray<NSValue *> *sizes = [NSMutableArray array];
    for (NSString *identifier in ids) {
        [sizes addObject:[NSValue valueWithCGSize:[self.chips[identifier] chipSizeVertical:YES]]];
    }
    const CGSize gapSize = self.dragging != nil ? [self.dragging chipSizeVertical:YES] : CGSizeZero;
    const CGFloat limit = [self leftBottom] - [self leftTop];
    // Like the real column: each goes in the first column with room.
    NSMutableArray<NSValue *> *items = [sizes mutableCopy];
    if (gap != NSNotFound) [items insertObject:[NSValue valueWithCGSize:gapSize] atIndex:MIN(gap, items.count)];
    NSMutableArray<NSNumber *> *used = [NSMutableArray array];
    NSMutableArray<NSNumber *> *widths = [NSMutableArray array];
    NSMutableArray<NSNumber *> *column = [NSMutableArray array];
    NSMutableArray<NSNumber *> *tops = [NSMutableArray array];
    for (NSValue *value in items) {
        const CGSize size = value.CGSizeValue;
        NSUInteger target = NSNotFound;
        for (NSUInteger index = 0; index < used.count; index++) {
            if (used[index].doubleValue + 8.0 + size.height <= limit) { target = index; break; }
        }
        if (target == NSNotFound) {
            [used addObject:@(-8.0)];
            [widths addObject:@0];
            target = used.count - 1;
        }
        [tops addObject:@(used[target].doubleValue + 8.0)];
        [column addObject:@(target)];
        used[target] = @(used[target].doubleValue + 8.0 + size.height);
        widths[target] = @(MAX(widths[target].doubleValue, size.width));
    }
    NSMutableArray<NSNumber *> *columnX = [NSMutableArray array];
    CGFloat x = 10.0, height = 0.0;
    for (NSUInteger index = 0; index < widths.count; index++) {
        [columnX addObject:@(x)];
        x += widths[index].doubleValue + 8.0;
        height = MAX(height, used[index].doubleValue);
    }
    NSMutableArray<NSValue *> *local = [NSMutableArray array];
    for (NSUInteger index = 0; index < items.count; index++) {
        if (gap != NSNotFound && index == MIN(gap, sizes.count)) continue;
        const CGSize size = items[index].CGSizeValue;
        const NSUInteger c = column[index].unsignedIntegerValue;
        const CGFloat cx = columnX[c].doubleValue + round((widths[c].doubleValue - size.width) * 0.5);
        [local addObject:[NSValue valueWithCGRect:CGRectMake(cx, tops[index].doubleValue, size.width, size.height)]];
    }
    const CGFloat centerY = round(CGRectGetHeight(self.playerView.bounds) * 0.5) + 6.0;
    const CGFloat top = MIN(MAX([self leftTop], round(centerY - height * 0.5)), MAX([self leftTop], [self leftBottom] - height));
    NSMutableArray<NSValue *> *frames = [NSMutableArray array];
    for (NSValue *value in local) {
        CGRect frame = CGRectOffset(value.CGRectValue, 0.0, top);
        [frames addObject:[NSValue valueWithCGRect:[self.playerView convertRect:frame toView:self]]];
    }
    return frames;
}

- (NSArray<NSValue *> *)framesForZone:(NSString *)zone gap:(NSUInteger)gap gapWidth:(CGFloat)gapWidth {
    if ([zone isEqualToString:YTKACEOverlayZoneLeft]) {
        NSArray<NSValue *> *column = [self leftFrames:self.zones[zone] ?: @[] gap:gap];
        if (![self mirrorsZone:YTKACEOverlayZoneTop]) return column;
        // With the top row mirrored the column moves to the player's right edge.
        const CGRect player = [self.playerView convertRect:self.playerView.bounds toView:self];
        NSMutableArray<NSValue *> *mirrored = [NSMutableArray array];
        for (NSValue *value in column) {
            CGRect frame = value.CGRectValue;
            frame.origin.x = CGRectGetMinX(player) + CGRectGetMaxX(player) - CGRectGetMaxX(frame);
            [mirrored addObject:[NSValue valueWithCGRect:frame]];
        }
        return mirrored;
    }
    NSArray *ids = self.zones[zone] ?: @[];
    UIView *panel = nil;
    CGFloat top = 0.0;
    if ([zone isEqualToString:YTKACEHiddenZone]) {
        panel = self.trayView;
        top = 34.0;
    } else if ([zone isEqualToString:YTKACEMenuZone]) {
        panel = self.menuView;
        top = 34.0;
    } else if ([zone isEqualToString:YTKACEOverlayZoneFullscreen]) {
        panel = self.fullscreenView;
        top = 10.0;
    } else {
        NSArray<NSValue *> *row = [self rowFrames:ids zone:zone gap:gap gapWidth:gapWidth];
        if (![self mirrorsZone:zone]) return row;
        // Mirrored like YouTube mirrors its top row in a right-to-left language.
        const CGRect player = [self.playerView convertRect:self.playerView.bounds toView:self];
        NSMutableArray<NSValue *> *mirrored = [NSMutableArray array];
        for (NSValue *value in row) {
            CGRect frame = value.CGRectValue;
            frame.origin.x = CGRectGetMinX(player) + CGRectGetMaxX(player) - CGRectGetMaxX(frame);
            [mirrored addObject:[NSValue valueWithCGRect:frame]];
        }
        return mirrored;
    }
    NSMutableArray *frames = [NSMutableArray array];
    NSArray<NSValue *> *local = panel == self.fullscreenView
        ? [self barFrames:ids gap:gap gapWidth:gapWidth width:CGRectGetWidth(panel.bounds) top:top]
        : [self flowFrames:ids gap:gap gapWidth:gapWidth width:CGRectGetWidth(panel.bounds) top:top];
    for (NSValue *frame in local) {
        [frames addObject:[NSValue valueWithCGRect:[panel convertRect:frame.CGRectValue toView:self]]];
    }
    // More videos sits at the right end, like the real bar.
    if (panel == self.fullscreenView && [ids.lastObject isEqualToString:@"yt.more"] && frames.count == ids.count) {
        CGRect more = [frames.lastObject CGRectValue];
        more.origin.x = CGRectGetMaxX([panel convertRect:panel.bounds toView:self]) - 10.0 - CGRectGetWidth(more);
        frames[frames.count - 1] = [NSValue valueWithCGRect:more];
    }
    // YouTube mirrors the fullscreen bar too: More videos on the left, the buttons from the right.
    if (panel == self.fullscreenView && [self mirrorsZone:zone]) {
        const CGRect bounds = [panel convertRect:panel.bounds toView:self];
        for (NSUInteger index = 0; index < frames.count; index++) {
            CGRect frame = [frames[index] CGRectValue];
            frame.origin.x = CGRectGetMinX(bounds) + CGRectGetMaxX(bounds) - CGRectGetMaxX(frame);
            frames[index] = [NSValue valueWithCGRect:frame];
        }
    }
    return frames;
}

- (void)layoutChipsAnimated:(BOOL)animated {
    void (^apply)(void) = ^{
        for (NSString *zone in [self allZones]) {
            const BOOL target = self.dragging != nil && [zone isEqualToString:self.targetZone];
            NSArray<NSValue *> *frames = [self framesForZone:zone gap:target ? self.targetIndex : NSNotFound
                                                    gapWidth:target ? [self.dragging chipWidth] : 0.0];
            NSArray<NSString *> *ids = self.zones[zone];
            const CGFloat scale = [zone isEqualToString:YTKACEOverlayZoneFullscreen]
                ? [self barScaleForWidth:CGRectGetWidth(self.fullscreenView.bounds)] : 1.0;
            for (NSUInteger index = 0; index < ids.count && index < frames.count; index++) {
                YTKACELayoutChip *chip = self.chips[ids[index]];
                chip.inTray = [zone isEqualToString:YTKACEHiddenZone] || [zone isEqualToString:YTKACEMenuZone];
                chip.vertical = [zone isEqualToString:YTKACEOverlayZoneLeft];
                const CGSize size = frames[index].CGRectValue.size;
                chip.bounds = (CGRect){CGPointZero, CGSizeMake(size.width / scale, size.height / scale)};
                if (chip != self.dragging) chip.transform = CGAffineTransformMakeScale(scale, scale);
                chip.center = CGPointMake(CGRectGetMidX(frames[index].CGRectValue),
                                          CGRectGetMidY(frames[index].CGRectValue));
            }
        }
        [self layoutPillBackground];
        self.trayEmptyLabel.alpha = [self.zones[YTKACEHiddenZone] count] == 0 &&
            ![self.targetZone isEqualToString:YTKACEHiddenZone] ? 1.0 : 0.0;
        self.menuEmptyLabel.alpha = [self.zones[YTKACEMenuZone] count] == 0 &&
            ![self.targetZone isEqualToString:YTKACEMenuZone] ? 1.0 : 0.0;
    };
    if (!animated) {
        apply();
        return;
    }
    [UIView animateWithDuration:0.38 delay:0.0 usingSpringWithDamping:0.78 initialSpringVelocity:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:apply completion:nil];
}

// One pill behind YouTube's bar buttons and ours, like the real bar.
- (void)layoutPillBackground {
    CGRect pill = CGRectNull;
    for (NSString *identifier in self.zones[YTKACEOverlayZoneFullscreen]) {
        if ([identifier isEqualToString:@"yt.more"]) continue;
        YTKACELayoutChip *chip = self.chips[identifier];
        if (chip == self.dragging) continue;
        const CGFloat scale = chip.transform.a > 0.0 ? chip.transform.a : 1.0;
        const CGSize size = CGSizeMake(chip.bounds.size.width * scale, chip.bounds.size.height * scale);
        CGRect frame = [self convertRect:CGRectMake(chip.center.x - size.width * 0.5, chip.center.y - size.height * 0.5,
                                                    size.width, size.height)
                                  toView:self.fullscreenView];
        // only the first line
        if (!CGRectIsNull(pill) && CGRectGetMinY(frame) > CGRectGetMinY(pill) + 1.0) continue;
        pill = CGRectIsNull(pill) ? frame : CGRectUnion(pill, frame);
    }
    self.pillBackground.hidden = CGRectIsNull(pill);
    if (CGRectIsNull(pill)) return;
    const CGFloat barScale = [self barScaleForWidth:CGRectGetWidth(self.fullscreenView.bounds)];
    self.pillBackground.frame = CGRectInset(pill, -5.0 * barScale, -4.0 * barScale);
    self.pillBackground.layer.cornerRadius = CGRectGetHeight(self.pillBackground.frame) * 0.5;
}

#pragma mark - Dragging

- (UIColor *)trayBorderColor {
    return [UIColor.separatorColor resolvedColorWithTraitCollection:self.traitCollection];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    if (self.dragging == nil) {
        self.trayView.layer.borderColor = [self trayBorderColor].CGColor;
        self.menuView.layer.borderColor = [self trayBorderColor].CGColor;
    }
}

- (NSString *)zoneAtPoint:(CGPoint)point {
    if (CGRectContainsPoint(CGRectInset(self.fullscreenView.frame, -4.0, -4.0), point)) {
        return YTKACEOverlayZoneFullscreen;
    }
    if (CGRectContainsPoint(CGRectInset(self.menuView.frame, -4.0, -4.0), point)) return YTKACEMenuZone;
    if (point.y > CGRectGetMaxY(self.playerView.frame) + 6.0) return YTKACEHiddenZone;
    if (point.x < CGRectGetMinX(self.playerView.frame) - 20.0 || point.x > CGRectGetMaxX(self.playerView.frame) + 20.0 ||
        point.y < CGRectGetMinY(self.playerView.frame) - 30.0) {
        return YTKACEHiddenZone;
    }
    CGPoint local = [self convertPoint:point toView:self.playerView];
    const CGFloat edgeX = [self mirrorsZone:YTKACEOverlayZoneTop] ? CGRectGetWidth(self.playerView.bounds) - local.x : local.x;
    if (edgeX < 58.0 && local.y > [self leftTop] - 4.0 && local.y < [self leftBottom] + 4.0) return YTKACEOverlayZoneLeft;
    NSString *best = YTKACEOverlayZoneBelow;
    CGFloat distance = CGFLOAT_MAX;
    for (NSString *zone in [self playerZones]) {
        const CGFloat delta = fabs(local.y - [self rowCenterY:zone]);
        if (delta < distance) {
            distance = delta;
            best = zone;
        }
    }
    return best;
}

// The rows YouTube mirrors in a right-to-left language: its top row, what sits under it, and the
// fullscreen bar. Its bottom row it doesn't.
- (BOOL)mirrorsZone:(NSString *)zone {
    if (UIApplication.sharedApplication.userInterfaceLayoutDirection != UIUserInterfaceLayoutDirectionRightToLeft) return NO;
    return [zone isEqualToString:YTKACEOverlayZoneTop] || [zone isEqualToString:YTKACEOverlayZoneBelow] ||
        [zone isEqualToString:YTKACEOverlayZoneFullscreen];
}

- (NSUInteger)indexInZone:(NSString *)zone atPoint:(CGPoint)point {
    NSArray<NSValue *> *frames = [self framesForZone:zone gap:NSNotFound gapWidth:0.0];
    const BOOL flow = [zone isEqualToString:YTKACEHiddenZone] || [zone isEqualToString:YTKACEMenuZone] ||
        [zone isEqualToString:YTKACEOverlayZoneFullscreen];
    NSUInteger index = 0;
    if ([zone isEqualToString:YTKACEOverlayZoneLeft]) {
        for (NSValue *value in frames) {
            const CGRect frame = value.CGRectValue;
            if (point.x > CGRectGetMaxX(frame) + 4.0 ||
                (point.x >= CGRectGetMinX(frame) - 4.0 && point.y > CGRectGetMidY(frame))) index++;
        }
        return index;
    }
    for (NSValue *value in frames) {
        CGRect frame = value.CGRectValue;
        const BOOL sameLine = point.y < CGRectGetMaxY(frame) + 4.0;
        const BOOL before = flow
            ? (point.y > CGRectGetMaxY(frame) + 4.0 ||
               (sameLine && ([self mirrorsZone:zone] ? point.x < CGRectGetMidX(frame) : point.x > CGRectGetMidX(frame))))
            : ([self mirrorsZone:zone] ? point.x < CGRectGetMidX(frame) : point.x > CGRectGetMidX(frame));
        if (before) index++;
    }
    return index;
}

- (void)updateZoneHighlight {
    const BOOL panel = [self.targetZone isEqualToString:YTKACEHiddenZone] ||
                       [self.targetZone isEqualToString:YTKACEMenuZone] ||
                       [self.targetZone isEqualToString:YTKACEOverlayZoneFullscreen];
    self.menuView.layer.borderColor = (self.dragging != nil && [self.targetZone isEqualToString:YTKACEMenuZone]
        ? UIColor.systemBlueColor : [self trayBorderColor]).CGColor;
    self.trayView.layer.borderColor = (self.dragging != nil && [self.targetZone isEqualToString:YTKACEHiddenZone]
        ? UIColor.systemBlueColor : [self trayBorderColor]).CGColor;
    self.fullscreenView.layer.borderColor = (self.dragging != nil && [self.targetZone isEqualToString:YTKACEOverlayZoneFullscreen]
        ? UIColor.systemBlueColor : [UIColor colorWithWhite:1.0 alpha:0.14]).CGColor;
    if (self.dragging == nil || panel) {
        self.zoneHighlight.alpha = 0.0;
        return;
    }
    const CGFloat centerY = [self rowCenterY:self.targetZone];
    CGRect frame = CGRectMake(6.0, centerY - YTKACEChipHeight * 0.5 - 4.0,
                              CGRectGetWidth(self.playerView.bounds) - 12.0, YTKACEChipHeight + 8.0);
    if ([self.targetZone isEqualToString:YTKACEOverlayZoneLeft]) {
        CGFloat right = 10.0 + YTKACEChipHeight;
        for (NSValue *value in [self framesForZone:YTKACEOverlayZoneLeft gap:self.targetIndex gapWidth:0.0]) {
            right = MAX(right, CGRectGetMaxX([self convertRect:value.CGRectValue toView:self.playerView]));
        }
        const BOOL mirrored = [self mirrorsZone:YTKACEOverlayZoneTop];
        CGFloat edge = mirrored ? CGRectGetWidth(self.playerView.bounds) - 10.0 - YTKACEChipHeight : 0.0;
        if (mirrored) {
            for (NSValue *value in [self framesForZone:YTKACEOverlayZoneLeft gap:self.targetIndex gapWidth:0.0]) {
                edge = MIN(edge, CGRectGetMinX([self convertRect:value.CGRectValue toView:self.playerView]));
            }
            const CGFloat maxX = CGRectGetWidth(self.playerView.bounds) - 6.0;
            frame = CGRectMake(edge - 4.0, [self leftTop] - 4.0, maxX - edge + 4.0, [self leftBottom] - [self leftTop] + 8.0);
        } else {
            frame = CGRectMake(6.0, [self leftTop] - 4.0, right - 2.0, [self leftBottom] - [self leftTop] + 8.0);
        }
    }
    if ([self.targetZone isEqualToString:YTKACEOverlayZoneBottom]) {
        frame.size.width = [self rowRight:self.targetZone] - 2.0;
    }
    self.zoneHighlight.frame = [self.playerView convertRect:frame toView:self];
    self.zoneHighlight.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    self.zoneHighlight.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];
    self.zoneHighlight.alpha = 1.0;
}

- (void)renameChip:(UITapGestureRecognizer *)recognizer {
    YTKACELayoutChip *chip = (YTKACELayoutChip *)recognizer.view;
    UIResponder *responder = self;
    while (responder != nil && ![responder isKindOfClass:UIViewController.class]) responder = responder.nextResponder;
    UIViewController *controller = (UIViewController *)responder;
    if (controller == nil || chip.identifier.length == 0) return;
    NSString *defaultName = nil;
    for (NSDictionary *button in YTKACEOverlayButtonCatalog()) {
        if ([button[@"id"] isEqualToString:chip.identifier]) defaultName = YTKACELocalized(button[@"title"]);
    }
    if (defaultName == nil) defaultName = YTKACELocalized(YTKACENativeItem(chip.identifier)[@"title"]);
    // Loop's ⋯ row reads "Loop · On", so its "On" can be renamed too.
    NSString *onKey = [chip.identifier isEqualToString:@"loop"] ? [chip.identifier stringByAppendingString:@".on"] : nil;
    NSDictionary *names = [NSUserDefaults.standardUserDefaults dictionaryForKey:YTKACEOverlayNamesKey];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:YTKACELocalized(@"Rename Button")
        message:YTKACELocalized(@"Leave blank to restore the default name.") preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = defaultName;
        field.text = names[chip.identifier];
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    if (onKey != nil) {
        [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
            field.placeholder = YTKACELocalized(@"On");
            field.text = names[onKey];
            field.clearButtonMode = UITextFieldViewModeWhileEditing;
        }];
    }
    [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    __weak YTKACELayoutChip *weakChip = chip;
    [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Save") style:UIAlertActionStyleDefault
        handler:^(__unused UIAlertAction *action) {
            NSMutableDictionary *updated = [names mutableCopy] ?: [NSMutableDictionary dictionary];
            NSString *value = [alert.textFields.firstObject.text
                stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (value.length == 0) [updated removeObjectForKey:chip.identifier];
            else updated[chip.identifier] = value;
            if (onKey != nil) {
                NSString *on = [alert.textFields.lastObject.text
                    stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
                if (on.length == 0) [updated removeObjectForKey:onKey];
                else updated[onKey] = on;
            }
            [NSUserDefaults.standardUserDefaults setObject:updated forKey:YTKACEOverlayNamesKey];
            NSString *oldTitle = weakChip.title;
            weakChip.title = YTKACEOverlayButtonName(chip.identifier, defaultName);
            weakChip.accessibilityLabel = weakChip.title;
            // Buttons drawn as their name (no icon) show the new one.
            if ([weakChip.label.text isEqualToString:oldTitle]) {
                weakChip.label.text = weakChip.title;
                [self setNeedsLayout];
            }
            [self setHint:weakChip.title];
        }]];
    [controller presentViewController:alert animated:YES completion:nil];
}

- (void)handleDrag:(UILongPressGestureRecognizer *)recognizer {
    YTKACELayoutChip *chip = (YTKACELayoutChip *)recognizer.view;
    const CGPoint point = [recognizer locationInView:self];
    switch (recognizer.state) {
        case UIGestureRecognizerStateBegan: {
            self.dragging = chip;
            for (NSString *zone in self.zones) {
                NSUInteger index = [self.zones[zone] indexOfObject:chip.identifier];
                if (index == NSNotFound) continue;
                [self.zones[zone] removeObjectAtIndex:index];
                self.targetZone = zone;
                self.targetIndex = index;
            }
            self.dragOffset = CGPointMake(point.x - chip.center.x, point.y - chip.center.y);
            [self enclosingScrollView].scrollEnabled = NO;
            [self bringSubviewToFront:chip];
            chip.layer.shadowColor = UIColor.blackColor.CGColor;
            chip.layer.shadowOpacity = 0.35;
            chip.layer.shadowRadius = 10.0;
            chip.layer.shadowOffset = CGSizeMake(0.0, 6.0);
            [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
            [self.selectionFeedback prepare];
            [self setHint:chip.title];
            [UIView animateWithDuration:0.25 delay:0.0 usingSpringWithDamping:0.7 initialSpringVelocity:0.0
                                options:UIViewAnimationOptionAllowUserInteraction animations:^{
                chip.transform = CGAffineTransformMakeScale(1.2, 1.2);
                [self updateZoneHighlight];
                [self layoutPillBackground];
            } completion:nil];
            break;
        }
        case UIGestureRecognizerStateChanged: {
            chip.center = CGPointMake(point.x - self.dragOffset.x, point.y - self.dragOffset.y);
            NSString *zone = [self zoneAtPoint:point];
            // YouTube's buttons stay in their own row; anywhere else on the
            // player puts them back there.
            if (![self kind:chip.kind allowsZone:zone] ||
                ([zone isEqualToString:YTKACEMenuZone] && !YTKACEMenuable(chip.identifier))) {
                zone = [self homeZoneForKind:chip.kind];
            }
            NSUInteger index = [self indexInZone:zone atPoint:point];
            index = [self clampIndex:index zone:zone kind:chip.kind identifier:chip.identifier];
            if (![zone isEqualToString:self.targetZone] || index != self.targetIndex) {
                self.targetZone = zone;
                self.targetIndex = index;
                chip.inTray = [zone isEqualToString:YTKACEHiddenZone] || [zone isEqualToString:YTKACEMenuZone];
                const BOOL vertical = [zone isEqualToString:YTKACEOverlayZoneLeft];
                if (chip.vertical != vertical) {
                    chip.vertical = vertical;
                    const CGSize size = [chip chipSizeVertical:vertical];
                    [UIView animateWithDuration:0.2 animations:^{
                        chip.bounds = (CGRect){CGPointZero, size};
                        [chip layoutIfNeeded];
                    }];
                }
                [self.selectionFeedback selectionChanged];
                [self.selectionFeedback prepare];
                [UIView animateWithDuration:0.2 animations:^{ [self updateZoneHighlight]; }];
                [self layoutChipsAnimated:YES];
            }
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            NSString *dropped = self.targetZone ?: [self homeZoneForKind:chip.kind];
            if (self.zones[dropped] == nil) self.zones[dropped] = [NSMutableArray array];
            NSMutableArray *ids = self.zones[dropped];
            [ids insertObject:chip.identifier atIndex:MIN(self.targetIndex, ids.count)];
            // Previous and next are one setting; they go together.
            NSString *partner = [chip.identifier isEqualToString:@"yt.previous"] ? @"yt.next"
                : ([chip.identifier isEqualToString:@"yt.next"] ? @"yt.previous" : nil);
            if (partner != nil && ![ids containsObject:partner]) {
                for (NSString *zone in self.zones) [self.zones[zone] removeObject:partner];
                if ([dropped isEqualToString:YTKACECenterZone]) {
                    [ids insertObject:partner atIndex:[self clampIndex:0 zone:dropped kind:YTKACEItemCenter
                                                            identifier:partner]];
                } else {
                    [ids insertObject:partner atIndex:MIN([ids indexOfObject:chip.identifier] + 1, ids.count)];
                }
            }
            self.dragging = nil;
            self.targetZone = nil;
            [self enclosingScrollView].scrollEnabled = YES;
            [self setHint:nil];
            [self save:chip.identifier zone:dropped];
            [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
            [self setNeedsLayout];
            [UIView animateWithDuration:0.42 delay:0.0 usingSpringWithDamping:0.72 initialSpringVelocity:0.0
                                options:UIViewAnimationOptionBeginFromCurrentState animations:^{
                chip.transform = CGAffineTransformIdentity;
                chip.layer.shadowOpacity = 0.0;
                [self updateZoneHighlight];
                [self layoutIfNeeded];
                [self layoutChipsAnimated:NO];
            } completion:nil];
            if (self.heightHandler != nil) self.heightHandler();
            break;
        }
        default:
            break;
    }
}

#pragma mark - Saving

// The new order of the shown ones, with hidden ones kept where they were.
static NSArray<NSString *> *YTKACEMergeOrder(NSArray<NSString *> *old, NSArray<NSString *> *shown) {
    NSMutableArray *result = [old mutableCopy];
    NSUInteger cursor = 0;
    for (NSUInteger index = 0; index < result.count && cursor < shown.count; index++) {
        if ([shown containsObject:result[index]]) result[index] = shown[cursor++];
    }
    return result;
}

- (NSArray<NSString *> *)savedOrderForZone:(NSString *)zone kind:(YTKACEItemKind)kind prefix:(NSUInteger)prefix
                                      base:(NSArray<NSString *> *)base {
    NSMutableArray *natives = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSMutableArray *> *after = [NSMutableDictionary dictionary];
    NSString *anchor = @"";
    for (NSString *other in self.zones[zone]) {
        const YTKACEItemKind otherKind = YTKACEKindOf(other);
        if (otherKind == kind) {
            anchor = [other substringFromIndex:prefix];
            [natives addObject:anchor];
        } else if (otherKind == YTKACEItemOurs) {
            if (after[anchor] == nil) after[anchor] = [NSMutableArray array];
            [after[anchor] addObject:other];
        }
    }
    NSMutableArray *order = [NSMutableArray arrayWithArray:after[@""] ?: @[]];
    for (NSString *name in YTKACEMergeOrder(base, natives)) {
        [order addObject:name];
        [order addObjectsFromArray:after[name] ?: @[]];
    }
    return order;
}

- (void)save:(NSString *)identifier zone:(NSString *)zone {
    self.saving = YES;
    // YTKACE's rows.
    NSMutableDictionary *layout = [NSMutableDictionary dictionary];
    for (NSString *row in YTKACEOverlayZones()) {
        NSMutableArray *ours = [NSMutableArray array];
        for (NSString *other in self.zones[row]) {
            if (YTKACEKindOf(other) == YTKACEItemOurs) [ours addObject:other];
        }
        layout[row] = ours;
    }
    YTKACESetOverlayLayout(layout);
    if (YTKACEKindOf(identifier) == YTKACEItemOurs) {
        YTKACESetOverlayButtonEnabled(identifier, ![zone isEqualToString:YTKACEHiddenZone]);
    }
    // YouTube's: hidden or not, and their order.
    NSArray *hidden = self.zones[YTKACEHiddenZone];
    for (NSDictionary *item in YTKACENativeItems()) {
        const BOOL hide = [hidden containsObject:item[@"id"]];
        if (YTKACEStoredBool(item[@"key"]) != hide) YTKACESetPreference(item[@"key"], hide);
    }
    // Both orders name YouTube's buttons (hidden ones too) and ours, each of
    // ours after the YouTube button before it.
    YTKACESetNativeTopOrder([self savedOrderForZone:YTKACEOverlayZoneTop kind:YTKACEItemNativeTop prefix:3
                                               base:YTKACENativeTopOrder()]);
    NSMutableArray *order = [[self savedOrderForZone:YTKACEOverlayZoneFullscreen kind:YTKACEItemPill prefix:8
                                                base:YTKACEPillOrder()] mutableCopy];
    // What's in the ⋯ panel, YouTube's buttons by name; ours are saved with
    // the layout above.
    NSMutableArray *menu = [NSMutableArray array];
    for (NSString *identifier in self.zones[YTKACEMenuZone]) {
        if (YTKACEKindOf(identifier) == YTKACEItemPill) [menu addObject:[identifier substringFromIndex:8]];
    }
    YTKACESetPreferenceObject(YTKACEFullscreenMenuKey, menu.count != 0 ? menu : nil);
    YTKACESetPreferenceObject(YTKACEFullscreenOrderKey,
                              [order isEqualToArray:YTKACEPillDefaultOrder()] ? nil : order);
    self.saving = NO;
    if (self.changeHandler != nil) self.changeHandler();
}

- (void)animateToModel {
    [self setNeedsLayout];
    [UIView animateWithDuration:0.42 delay:0.0 usingSpringWithDamping:0.78 initialSpringVelocity:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        [self layoutIfNeeded];
        [self layoutChipsAnimated:NO];
    } completion:nil];
}

// Back to the standard spots and order; what's hidden stays hidden.
- (void)resetLayout {
    self.saving = YES;
    YTKACESetOverlayLayout(nil);
    YTKACESetNativeTopOrder(nil);
    YTKACESetPreferenceObject(YTKACEFullscreenOrderKey, nil);
    YTKACESetPreferenceObject(YTKACEFullscreenMenuKey, nil);
    self.saving = NO;
    [self loadModel];
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    [self animateToModel];
    if (self.changeHandler != nil) self.changeHandler();
    if (self.heightHandler != nil) self.heightHandler();
}

@end
