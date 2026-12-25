#import "CCSpeedSliderView.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"

#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import <objc/message.h>
#import <objc/runtime.h>

extern double YTKACECurrentPlaybackRate(void);
extern void YTKACEApplySpeedRateFromSlider(double rate, UIView * _Nullable overlay);

static NSString *const kYTKACESpeedStyleKey = @"YTKACE.Preference.Player.SpeedButtonStyle";
static NSString *const kYTKACECCSliderLastRateKey = @"YTKACE.Preference.Player.CCSliderLastRate";
static const NSInteger kYTKACESpeedStyleCCSlider = 2;

static const double kMinSpeed = 1.0;
static const double kMaxSpeed = 5.0;
static const double kSpeedSpan = 4.0;
static const double kDefaultToggleSpeed = 3.0;
static const double kRememberThresholdSpeed = 1.10;
static const double kSettleEpsilon = 0.0005;

static const CGFloat kHitContainerMinWidth = 62.0;
static const CGFloat kHitVerticalPadding = 10.0;
static const CGFloat kFineModeEnterOffsetX = 44.0;
static const CGFloat kFineModeExitOffsetX = 28.0;
static const double kFineModeSensitivity = 0.36;

static const CGFloat kPressScaleX = 1.055;
static const CGFloat kPressScaleY = 1.018;
static const CGFloat kRubberBandMaxExtraHeight = 0.085;
static const CGFloat kRubberBandMaxNarrowWidth = 0.042;
static const CGFloat kRubberBandDivisorPoints = 54.0;

static const CGFloat kBubbleGap = 12.0;
static const CGFloat kBubbleMinFraction = 0.12;
static const CGFloat kBubbleMaxFraction = 0.88;

static const double kEasingDrag = 22.0;
static const double kEasingTap = 12.0;
static const CFTimeInterval kExternalIgnoreGrace = 0.35;

// Magnetic detents on 0.50× multiples (1.5, 2.0, 2.5, 3.0, 3.5, 4.0, 4.5).
static const double kDetentStep = 0.50;
static const double kDetentIntegerCapture = 0.080;
static const double kDetentIntegerBreakaway = 0.125;
static const double kDetentHalfCapture = 0.065;
static const double kDetentHalfBreakaway = 0.105;
static const double kDetentRearmMargin = 0.050;
static const CGFloat kDetentFlickBypassVelocity = 450.0;

static const CGFloat kArcSweepDegrees = 250.0;
static const CGFloat kNeedleMaxAngleDegrees = 122.0;

static inline double YTKACECCClampSpeed(double value) {
    if (!isfinite(value)) return kMinSpeed;
    return fmin(kMaxSpeed, fmax(kMinSpeed, value));
}

static inline double YTKACECCSnapSpeed(double value) {
    return YTKACECCClampSpeed(round(value * 20.0) / 20.0);
}

static inline double YTKACECCSmoothStep(double t) {
    if (t <= 0.0) return 0.0;
    if (t >= 1.0) return 1.0;
    return t * t * (3.0 - 2.0 * t);
}

static inline CGFloat YTKACECCDegToRad(CGFloat deg) {
    return deg * (CGFloat)(M_PI / 180.0);
}

static inline CGFloat YTKACECCCornerRadiusForWidth(CGFloat width) {
    return fmin(19.0, fmax(15.0, round(width * (18.0 / 44.0) * 2.0) * 0.5));
}

static inline int YTKACECCIntegerBucket(double speed) {
    return (int)floor(YTKACECCClampSpeed(speed) + 0.0001);
}

static inline double YTKACECCNearestDetentAnchor(double rawSpeed) {
    double nearest = round(rawSpeed / kDetentStep) * kDetentStep;
    if (nearest <= kMinSpeed + 0.001 || nearest >= kMaxSpeed - 0.001) {
        return 0.0;
    }
    return nearest;
}

static inline BOOL YTKACECCDetentIsInteger(double anchor) {
    return fabs(anchor - round(anchor)) < 0.001;
}

static inline double YTKACECCDetentCaptureRadius(double anchor) {
    return YTKACECCDetentIsInteger(anchor) ? kDetentIntegerCapture : kDetentHalfCapture;
}

static inline double YTKACECCDetentBreakawayRadius(double anchor) {
    return YTKACECCDetentIsInteger(anchor) ? kDetentIntegerBreakaway : kDetentHalfBreakaway;
}

#pragma mark - Rolling Speed Digits

@interface YTKACECCDigitReel : UIView
@property (nonatomic, copy) NSArray<NSString *> *glyphs;
@property (nonatomic, strong) UIFont *font;
@property (nonatomic, strong) UIColor *textColor;
@property (nonatomic, strong) UIView *stripView;
@property (nonatomic, strong) NSMutableArray<UILabel *> *labels;
@property (nonatomic, strong) CAGradientLayer *fadeMask;
@property (nonatomic, assign) CGFloat rowHeight;
@property (nonatomic, assign) double position;
- (instancetype)initWithGlyphs:(NSArray<NSString *> *)glyphs
                          font:(UIFont *)font
                     textColor:(UIColor *)textColor;
- (void)applyPosition:(double)position;
- (CGSize)preferredSize;
@end

@implementation YTKACECCDigitReel

- (instancetype)initWithGlyphs:(NSArray<NSString *> *)glyphs
                          font:(UIFont *)font
                     textColor:(UIColor *)textColor {
    self = [super initWithFrame:CGRectZero];
    if (self != nil) {
        _glyphs = [glyphs copy];
        _font = font;
        _textColor = textColor;
        _labels = [NSMutableArray arrayWithCapacity:glyphs.count];
        self.userInteractionEnabled = NO;
        self.clipsToBounds = YES;

        _stripView = [[UIView alloc] initWithFrame:CGRectZero];
        _stripView.userInteractionEnabled = NO;
        [self addSubview:_stripView];

        for (NSString *glyph in _glyphs) {
            UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
            label.text = glyph;
            label.font = _font;
            label.textColor = _textColor;
            label.textAlignment = NSTextAlignmentCenter;
            label.userInteractionEnabled = NO;
            [_stripView addSubview:label];
            [_labels addObject:label];
        }

        _fadeMask = [CAGradientLayer layer];
        _fadeMask.startPoint = CGPointMake(0.5, 0.0);
        _fadeMask.endPoint = CGPointMake(0.5, 1.0);
        _fadeMask.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
        ];
        _fadeMask.locations = @[@0.0, @0.22, @0.78, @1.0];
        self.layer.mask = _fadeMask;
    }
    return self;
}

- (void)setFont:(UIFont *)font {
    if (font == nil) return;
    _font = font;
    for (UILabel *label in _labels) {
        label.font = font;
    }
    [self setNeedsLayout];
}

- (void)setTextColor:(UIColor *)textColor {
    if (textColor == nil) return;
    _textColor = textColor;
    for (UILabel *label in _labels) {
        label.textColor = textColor;
    }
}

- (CGSize)preferredSize {
    NSDictionary *attrs = @{NSFontAttributeName: _font};
    CGFloat maxWidth = 0.0;
    for (NSString *digit in @[@"0", @"1", @"2", @"3", @"4", @"5", @"6", @"7", @"8", @"9"]) {
        CGSize sz = [digit sizeWithAttributes:attrs];
        if (sz.width > maxWidth) maxWidth = sz.width;
    }
    CGFloat height = ceil(_font.lineHeight * 1.18);
    return CGSizeMake(ceil(maxWidth), height);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    const CGSize boundsSize = self.bounds.size;
    if (boundsSize.width <= 0.0 || boundsSize.height <= 0.0) return;

    _rowHeight = boundsSize.height;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _fadeMask.frame = self.bounds;
    _stripView.layer.transform = CATransform3DIdentity;
    _stripView.frame = CGRectMake(0.0, 0.0, boundsSize.width, _rowHeight * (CGFloat)_labels.count);
    for (NSUInteger i = 0; i < _labels.count; i++) {
        _labels[i].frame = CGRectMake(0.0, (CGFloat)i * _rowHeight, boundsSize.width, _rowHeight);
    }
    [CATransaction commit];
    [self applyPosition:_position];
}

- (void)applyPosition:(double)position {
    _position = position;
    if (_rowHeight <= 0.0) return;
    const CGFloat maxIdx = (CGFloat)(_labels.count > 0 ? _labels.count - 1 : 0);
    const CGFloat clamped = (CGFloat)fmin(fmax(position, 0.0), maxIdx);
    const CGFloat offsetY = -clamped * _rowHeight;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _stripView.layer.transform = CATransform3DMakeTranslation(0.0, offsetY, 0.0);
    [CATransaction commit];
}

@end

@interface YTKACECCRollingSpeedView : UIView
@property (nonatomic, assign) double speed;
@property (nonatomic, strong) UIFont *font;
@property (nonatomic, strong) UIColor *textColor;
- (instancetype)initWithFontSize:(CGFloat)fontSize weight:(UIFontWeight)weight;
@end

@implementation YTKACECCRollingSpeedView {
    YTKACECCDigitReel *_onesReel;
    UILabel *_dotLabel;
    YTKACECCDigitReel *_tenthsReel;
    YTKACECCDigitReel *_hundredthsReel;
    UILabel *_timesLabel;
    CGSize _cachedSlotSize;
    CGFloat _cachedDotWidth;
    CGFloat _cachedTimesWidth;
}

- (instancetype)initWithFontSize:(CGFloat)fontSize weight:(UIFontWeight)weight {
    self = [super initWithFrame:CGRectZero];
    if (self != nil) {
        self.userInteractionEnabled = NO;
        _speed = 1.0;
        _font = [UIFont monospacedDigitSystemFontOfSize:fontSize weight:weight];
        _textColor = UIColor.whiteColor;

        _onesReel = [[YTKACECCDigitReel alloc] initWithGlyphs:@[@"1", @"2", @"3", @"4", @"5"]
                                                         font:_font
                                                    textColor:_textColor];
        _tenthsReel = [[YTKACECCDigitReel alloc]
            initWithGlyphs:@[@"0", @"1", @"2", @"3", @"4", @"5", @"6", @"7", @"8", @"9", @"0"]
                      font:_font
                 textColor:_textColor];
        _hundredthsReel = [[YTKACECCDigitReel alloc] initWithGlyphs:@[@"0", @"5", @"0"]
                                                               font:_font
                                                          textColor:_textColor];
        _dotLabel = [self makeStaticLabel:@"."];
        _timesLabel = [self makeStaticLabel:@"\u00D7"];

        [self addSubview:_onesReel];
        [self addSubview:_dotLabel];
        [self addSubview:_tenthsReel];
        [self addSubview:_hundredthsReel];
        [self addSubview:_timesLabel];

        [self recomputeMetrics];
        [self updateReelsForSpeed:_speed];
    }
    return self;
}

- (UILabel *)makeStaticLabel:(NSString *)text {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.text = text;
    label.font = _font;
    label.textColor = _textColor;
    label.textAlignment = NSTextAlignmentCenter;
    label.userInteractionEnabled = NO;
    return label;
}

- (void)recomputeMetrics {
    NSDictionary *attrs = @{NSFontAttributeName: _font};
    _cachedSlotSize = [_onesReel preferredSize];
    _cachedDotWidth = ceil([@"." sizeWithAttributes:attrs].width);
    _cachedTimesWidth = ceil([@"\u00D7" sizeWithAttributes:attrs].width);
    [self invalidateIntrinsicContentSize];
}

- (void)setFont:(UIFont *)font {
    if (font == nil) return;
    _font = font;
    _onesReel.font = font;
    _tenthsReel.font = font;
    _hundredthsReel.font = font;
    _dotLabel.font = font;
    _timesLabel.font = font;
    [self recomputeMetrics];
    [self setNeedsLayout];
}

- (void)setTextColor:(UIColor *)textColor {
    if (textColor == nil) return;
    _textColor = textColor;
    _onesReel.textColor = textColor;
    _tenthsReel.textColor = textColor;
    _hundredthsReel.textColor = textColor;
    _dotLabel.textColor = textColor;
    _timesLabel.textColor = textColor;
}

- (CGSize)intrinsicContentSize {
    const CGFloat totalW = _cachedSlotSize.width * 3.0 + _cachedDotWidth + _cachedTimesWidth + 0.5;
    return CGSizeMake(ceil(totalW), _cachedSlotSize.height);
}

- (CGSize)sizeThatFits:(CGSize)size {
    (void)size;
    return [self intrinsicContentSize];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    const CGFloat digitW = _cachedSlotSize.width;
    const CGFloat h = _cachedSlotSize.height;
    const CGFloat totalW = digitW * 3.0 + _cachedDotWidth + _cachedTimesWidth + 0.5;
    CGFloat x = (CGRectGetWidth(self.bounds) - totalW) * 0.5;
    const CGFloat startY = (CGRectGetHeight(self.bounds) - h) * 0.5;

    _onesReel.frame = CGRectMake(x, startY, digitW, h);
    x += digitW;
    _dotLabel.frame = CGRectMake(x, startY, _cachedDotWidth, h);
    x += _cachedDotWidth;
    _tenthsReel.frame = CGRectMake(x, startY, digitW, h);
    x += digitW;
    _hundredthsReel.frame = CGRectMake(x, startY, digitW, h);
    x += digitW + 0.5;
    _timesLabel.frame = CGRectMake(x, startY, _cachedTimesWidth, h);
}

- (void)setSpeed:(double)speed {
    const double clamped = YTKACECCClampSpeed(speed);
    _speed = clamped;
    [self updateReelsForSpeed:clamped];
}

- (void)updateReelsForSpeed:(double)speed {
    double u = (speed - 1.0) * 20.0;
    if (u < 0.0) u = 0.0;
    if (u > 80.0) u = 80.0;

    int k = (int)floor(u + 1e-6);
    if (k >= 80) {
        [_onesReel applyPosition:4.0];
        [_tenthsReel applyPosition:0.0];
        [_hundredthsReel applyPosition:0.0];
        return;
    }

    double f = fmin(1.0, fmax(0.0, u - (double)k));
    const double eased = YTKACECCSmoothStep(f);
    const double hundredthsPos = (double)(k % 2) + eased;
    const int tenthsIdx = (k / 2) % 10;
    const double tenthsPos = (double)tenthsIdx + ((k % 2 == 1) ? eased : 0.0);
    const int onesIdx = k / 20;
    const double onesPos = (double)onesIdx + ((k % 20 == 19 && onesIdx < 4) ? eased : 0.0);

    [_onesReel applyPosition:onesPos];
    [_tenthsReel applyPosition:tenthsPos];
    [_hundredthsReel applyPosition:hundredthsPos];
}

@end

#pragma mark - Vector Speedometer Icon

@interface YTKACECCSpeedometerIconView : UIView
@property (nonatomic, assign) CGFloat progress;
@property (nonatomic, strong) UIColor *tintColorOverride;
- (instancetype)initWithTintColor:(UIColor *)tintColor;
@end

@implementation YTKACECCSpeedometerIconView {
    CAShapeLayer *_trackArc;
    CAShapeLayer *_progressArc;
    CAShapeLayer *_centerTick;
    CALayer *_needleContainer;
    CAShapeLayer *_needleShape;
    CAShapeLayer *_pivotDot;
    CGSize _lastLayoutSize;
}

- (instancetype)initWithTintColor:(UIColor *)tintColor {
    self = [super initWithFrame:CGRectZero];
    if (self != nil) {
        self.userInteractionEnabled = NO;
        _tintColorOverride = tintColor ?: UIColor.whiteColor;
        _progress = 0.0;

        _trackArc = [CAShapeLayer layer];
        _trackArc.fillColor = UIColor.clearColor.CGColor;
        _trackArc.lineCap = kCALineCapRound;
        _trackArc.lineJoin = kCALineJoinRound;
        [self.layer addSublayer:_trackArc];

        _progressArc = [CAShapeLayer layer];
        _progressArc.fillColor = UIColor.clearColor.CGColor;
        _progressArc.lineCap = kCALineCapRound;
        _progressArc.lineJoin = kCALineJoinRound;
        _progressArc.strokeStart = 0.0;
        _progressArc.strokeEnd = 0.0;
        [self.layer addSublayer:_progressArc];

        _centerTick = [CAShapeLayer layer];
        _centerTick.fillColor = UIColor.clearColor.CGColor;
        _centerTick.lineCap = kCALineCapRound;
        [self.layer addSublayer:_centerTick];

        _needleContainer = [CALayer layer];
        [self.layer addSublayer:_needleContainer];

        _needleShape = [CAShapeLayer layer];
        _needleShape.strokeColor = UIColor.clearColor.CGColor;
        [_needleContainer addSublayer:_needleShape];

        _pivotDot = [CAShapeLayer layer];
        _pivotDot.strokeColor = UIColor.clearColor.CGColor;
        [self.layer addSublayer:_pivotDot];

        [self applyColors];
    }
    return self;
}

- (void)setTintColorOverride:(UIColor *)tintColorOverride {
    if (tintColorOverride == nil) return;
    _tintColorOverride = tintColorOverride;
    [self applyColors];
}

- (void)applyColors {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _trackArc.strokeColor = [_tintColorOverride colorWithAlphaComponent:0.30].CGColor;
    _progressArc.strokeColor = _tintColorOverride.CGColor;
    _centerTick.strokeColor = [_tintColorOverride colorWithAlphaComponent:0.55].CGColor;
    _needleShape.fillColor = _tintColorOverride.CGColor;
    _pivotDot.fillColor = _tintColorOverride.CGColor;
    [CATransaction commit];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    const CGSize size = self.bounds.size;
    if (size.width <= 0.0 || size.height <= 0.0 || CGSizeEqualToSize(size, _lastLayoutSize)) {
        return;
    }
    _lastLayoutSize = size;

    const CGFloat side = fmin(size.width, size.height);
    const CGFloat lineWidth = fmax(1.4, side * 0.095);
    const CGFloat radius = side * 0.5 - lineWidth * 0.65;
    const CGPoint center = CGPointMake(size.width * 0.5, size.height * 0.54);

    const CGFloat halfSweep = kArcSweepDegrees * 0.5;
    UIBezierPath *arcPath = [UIBezierPath bezierPathWithArcCenter:center
                                                           radius:radius
                                                       startAngle:YTKACECCDegToRad(-90.0 - halfSweep)
                                                         endAngle:YTKACECCDegToRad(-90.0 + halfSweep)
                                                        clockwise:YES];

    const CGFloat tickOuter = radius - lineWidth * 0.10;
    const CGFloat tickInner = radius - side * 0.16;
    UIBezierPath *tickPath = [UIBezierPath bezierPath];
    [tickPath moveToPoint:CGPointMake(center.x, center.y - tickOuter)];
    [tickPath addLineToPoint:CGPointMake(center.x, center.y - tickInner)];

    const CGFloat needleLength = radius * 0.78;
    const CGFloat baseHalfW = side * 0.068;
    const CGFloat tipHalfW = side * 0.018;
    const CGFloat tailDrop = side * 0.04;
    UIBezierPath *needlePath = [UIBezierPath bezierPath];
    [needlePath moveToPoint:CGPointMake(-baseHalfW, tailDrop)];
    [needlePath addLineToPoint:CGPointMake(-tipHalfW, -needleLength)];
    [needlePath addArcWithCenter:CGPointMake(0.0, -needleLength)
                          radius:tipHalfW
                      startAngle:(CGFloat)M_PI
                        endAngle:0.0
                       clockwise:YES];
    [needlePath addLineToPoint:CGPointMake(baseHalfW, tailDrop)];
    [needlePath closePath];

    const CGFloat pivotRadius = side * 0.095;
    UIBezierPath *pivotPath = [UIBezierPath
        bezierPathWithOvalInRect:CGRectMake(center.x - pivotRadius,
                                            center.y - pivotRadius,
                                            pivotRadius * 2.0,
                                            pivotRadius * 2.0)];

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _trackArc.frame = self.bounds;
    _trackArc.lineWidth = lineWidth;
    _trackArc.path = arcPath.CGPath;
    _progressArc.frame = self.bounds;
    _progressArc.lineWidth = lineWidth;
    _progressArc.path = arcPath.CGPath;
    _centerTick.frame = self.bounds;
    _centerTick.lineWidth = fmax(1.0, lineWidth * 0.65);
    _centerTick.path = tickPath.CGPath;
    _needleContainer.bounds = CGRectZero;
    _needleContainer.position = center;
    _needleShape.path = needlePath.CGPath;
    _pivotDot.frame = self.bounds;
    _pivotDot.path = pivotPath.CGPath;
    [CATransaction commit];
    [self applyProgress:_progress];
}

- (void)setProgress:(CGFloat)progress {
    const CGFloat clamped = fmin(1.0, fmax(0.0, isfinite(progress) ? progress : 0.0));
    _progress = clamped;
    [self applyProgress:clamped];
}

- (void)applyProgress:(CGFloat)progress {
    const CGFloat angleRad = YTKACECCDegToRad(
        -kNeedleMaxAngleDegrees + progress * (kNeedleMaxAngleDegrees * 2.0));
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _progressArc.strokeEnd = progress;
    _needleContainer.transform = CATransform3DMakeRotation(angleRad, 0.0, 0.0, 1.0);
    [CATransaction commit];
}

@end

#pragma mark - Gesture Subclasses & DisplayLink Proxy

static BOOL YTKACECCIsAncestorRecognizer(UIGestureRecognizer *mine, UIGestureRecognizer *other) {
    if (mine == other || mine.view == nil || other.view == nil) return NO;
    return mine.view != other.view && [mine.view isDescendantOfView:other.view];
}

@interface YTKACECCSliderPanGestureRecognizer : UIPanGestureRecognizer
@end

@implementation YTKACECCSliderPanGestureRecognizer
- (BOOL)canPreventGestureRecognizer:(UIGestureRecognizer *)prevented {
    if (YTKACECCIsAncestorRecognizer(self, prevented)) return YES;
    return [super canPreventGestureRecognizer:prevented];
}
- (BOOL)canBePreventedByGestureRecognizer:(UIGestureRecognizer *)preventing {
    if (YTKACECCIsAncestorRecognizer(self, preventing)) return NO;
    return [super canBePreventedByGestureRecognizer:preventing];
}
@end

@interface YTKACECCSliderTapGestureRecognizer : UITapGestureRecognizer
@end

@implementation YTKACECCSliderTapGestureRecognizer
- (BOOL)canPreventGestureRecognizer:(UIGestureRecognizer *)prevented {
    if (YTKACECCIsAncestorRecognizer(self, prevented)) return YES;
    return [super canPreventGestureRecognizer:prevented];
}
- (BOOL)canBePreventedByGestureRecognizer:(UIGestureRecognizer *)preventing {
    if (YTKACECCIsAncestorRecognizer(self, preventing)) return NO;
    return [super canBePreventedByGestureRecognizer:preventing];
}
@end

@interface YTKACECCDisplayLinkProxy : NSObject
@property (nonatomic, weak) id target;
@property (nonatomic, assign) SEL selector;
- (instancetype)initWithTarget:(id)target selector:(SEL)selector;
- (void)tick:(CADisplayLink *)link;
@end

@implementation YTKACECCDisplayLinkProxy
- (instancetype)initWithTarget:(id)target selector:(SEL)selector {
    self = [super init];
    if (self != nil) {
        _target = target;
        _selector = selector;
    }
    return self;
}
- (void)tick:(CADisplayLink *)link {
    id target = _target;
    if (target == nil || _selector == NULL) {
        [link invalidate];
        return;
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    [target performSelector:_selector withObject:link];
#pragma clang diagnostic pop
}
@end

#pragma mark - YTKACECCSliderView

@interface YTKACECCSliderView : UIControl <UIGestureRecognizerDelegate>
@property (nonatomic, assign, readonly) double currentSpeed;
@property (nonatomic, assign, readonly, getter=isDragging) BOOL dragging;
@property (nonatomic, assign, readonly) CGSize capsuleSize;
@property (nonatomic, copy, nullable) void (^onSpeedChanged)(double speed, BOOL fromSwipe);
@property (nonatomic, copy, nullable) void (^onInteractionChanged)(BOOL interacting);
- (void)setExternalSpeed:(double)speed;
- (void)configureForCapsuleSize:(CGSize)capsuleSize;
- (BOOL)containsTouch:(UITouch *)touch;
- (BOOL)containsWindowPoint:(CGPoint)windowPoint;
- (void)pauseAnimations;
@end

@interface YTKACECCSliderView ()
@property (nonatomic, assign, readwrite) double currentSpeed;
@property (nonatomic, assign, readwrite, getter=isDragging) BOOL dragging;
@property (nonatomic, assign, readwrite) CGSize capsuleSize;
@end

@implementation YTKACECCSliderView {
    UIView *_capsuleTransformView;
    UIView *_shadowView;
    UIView *_clipView;
    UIVisualEffectView *_blurView;
    CALayer *_fillLayer;
    UIView *_whiteContentView;
    YTKACECCSpeedometerIconView *_whiteIcon;
    YTKACECCRollingSpeedView *_whiteDigits;
    UIView *_darkContentView;
    YTKACECCSpeedometerIconView *_darkIcon;
    YTKACECCRollingSpeedView *_darkDigits;
    CALayer *_darkMaskLayer;
    UIView *_borderView;

    UIView *_bubbleTransformView;
    UIView *_bubbleShadowView;
    UIView *_bubbleClipView;
    UIVisualEffectView *_bubbleBlurView;
    UIView *_bubbleBorderView;
    YTKACECCRollingSpeedView *_bubbleDigits;
    BOOL _bubbleVisible;

    CADisplayLink *_displayLink;
    CFTimeInterval _lastTimestamp;
    double _targetSpeed;
    double _displaySpeed;
    double _activeEasing;
    CFTimeInterval _externalIgnoreUntil;

    YTKACECCSliderPanGestureRecognizer *_panRecognizer;
    YTKACECCSliderTapGestureRecognizer *_doubleTapRecognizer;
    YTKACECCSliderTapGestureRecognizer *_singleTapBlocker;
    CGFloat _panStartX;
    CGFloat _lastPanY;
    BOOL _fineMode;
    double _rawPanSpeed;
    double _panInitialSpeed;
    double _detentLockedAnchor;
    double _escapedDetentAnchor;
    CGFloat _overscrollPoints;
    int _lastHapticBucket;
    BOOL _interactionNotified;

    UISelectionFeedbackGenerator *_selectionFeedback;
    UIImpactFeedbackGenerator *_impactFeedback;
    UIImpactFeedbackGenerator *_softDetentFeedback;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self != nil) {
        self.accessibilityIdentifier = @"YTKACECCSlider";
        self.accessibilityLabel = @"Playback Speed";
        self.isAccessibilityElement = YES;
        self.accessibilityTraits = UIAccessibilityTraitAdjustable;
        self.clipsToBounds = NO;
        self.backgroundColor = UIColor.clearColor;
        self.exclusiveTouch = YES;

        _capsuleSize = CGSizeMake(44.0, 192.0);
        _targetSpeed = kMinSpeed;
        _displaySpeed = kMinSpeed;
        _currentSpeed = kMinSpeed;
        _activeEasing = kEasingTap;
        _lastHapticBucket = 1;

        _selectionFeedback = [[UISelectionFeedbackGenerator alloc] init];
        _impactFeedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        _softDetentFeedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleSoft];

        [self buildCapsule];
        [self buildBubble];
        [self installGestures];
        [self updateAccessibilityValue];
        [self setupDisplayLink];
        [self layoutCapsuleAndBubble];
        [self renderCurrentState];
    }
    return self;
}

- (void)dealloc {
    [_displayLink invalidate];
    _displayLink = nil;
}

- (void)buildCapsule {
    UIColor *darkInk = [UIColor colorWithRed:(24.0 / 255.0)
                                       green:(24.0 / 255.0)
                                        blue:(27.0 / 255.0)
                                       alpha:1.0];

    _capsuleTransformView = [[UIView alloc] initWithFrame:CGRectZero];
    _capsuleTransformView.userInteractionEnabled = NO;
    _capsuleTransformView.clipsToBounds = NO;
    [self addSubview:_capsuleTransformView];

    _shadowView = [[UIView alloc] initWithFrame:CGRectZero];
    _shadowView.userInteractionEnabled = NO;
    _shadowView.backgroundColor = UIColor.clearColor;
    _shadowView.layer.shadowColor = UIColor.blackColor.CGColor;
    _shadowView.layer.shadowOpacity = 0.45f;
    _shadowView.layer.shadowRadius = 16.0;
    _shadowView.layer.shadowOffset = CGSizeMake(0.0, 6.0);
    [_capsuleTransformView addSubview:_shadowView];

    _clipView = [[UIView alloc] initWithFrame:CGRectZero];
    _clipView.userInteractionEnabled = NO;
    _clipView.clipsToBounds = YES;
    _clipView.layer.cornerCurve = kCACornerCurveContinuous;
    [_capsuleTransformView addSubview:_clipView];

    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    _blurView = [[UIVisualEffectView alloc] initWithEffect:blur];
    _blurView.userInteractionEnabled = NO;
    [_clipView addSubview:_blurView];

    _fillLayer = [CALayer layer];
    _fillLayer.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.95].CGColor;
    _fillLayer.actions = @{@"position": NSNull.null, @"bounds": NSNull.null, @"frame": NSNull.null};
    [_clipView.layer addSublayer:_fillLayer];

    _whiteContentView = [[UIView alloc] initWithFrame:CGRectZero];
    _whiteContentView.userInteractionEnabled = NO;
    [_clipView addSubview:_whiteContentView];

    _whiteIcon = [[YTKACECCSpeedometerIconView alloc] initWithTintColor:UIColor.whiteColor];
    [_whiteContentView addSubview:_whiteIcon];

    _whiteDigits = [[YTKACECCRollingSpeedView alloc] initWithFontSize:11.0 weight:UIFontWeightSemibold];
    _whiteDigits.textColor = UIColor.whiteColor;
    [_whiteContentView addSubview:_whiteDigits];

    _darkContentView = [[UIView alloc] initWithFrame:CGRectZero];
    _darkContentView.userInteractionEnabled = NO;
    [_clipView addSubview:_darkContentView];

    _darkIcon = [[YTKACECCSpeedometerIconView alloc] initWithTintColor:darkInk];
    [_darkContentView addSubview:_darkIcon];

    _darkDigits = [[YTKACECCRollingSpeedView alloc] initWithFontSize:11.0 weight:UIFontWeightSemibold];
    _darkDigits.textColor = darkInk;
    [_darkContentView addSubview:_darkDigits];

    _darkMaskLayer = [CALayer layer];
    _darkMaskLayer.backgroundColor = UIColor.blackColor.CGColor;
    _darkMaskLayer.actions = @{@"position": NSNull.null, @"bounds": NSNull.null, @"frame": NSNull.null};
    _darkContentView.layer.mask = _darkMaskLayer;

    _borderView = [[UIView alloc] initWithFrame:CGRectZero];
    _borderView.userInteractionEnabled = NO;
    _borderView.backgroundColor = UIColor.clearColor;
    _borderView.layer.cornerCurve = kCACornerCurveContinuous;
    _borderView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    [_capsuleTransformView addSubview:_borderView];
}

- (void)buildBubble {
    _bubbleTransformView = [[UIView alloc] initWithFrame:CGRectZero];
    _bubbleTransformView.userInteractionEnabled = NO;
    _bubbleTransformView.clipsToBounds = NO;
    _bubbleTransformView.alpha = 0.0;
    _bubbleTransformView.transform = CGAffineTransformMakeScale(0.84, 0.84);
    [self addSubview:_bubbleTransformView];

    _bubbleShadowView = [[UIView alloc] initWithFrame:CGRectZero];
    _bubbleShadowView.userInteractionEnabled = NO;
    _bubbleShadowView.backgroundColor = UIColor.clearColor;
    _bubbleShadowView.layer.shadowColor = UIColor.blackColor.CGColor;
    _bubbleShadowView.layer.shadowOpacity = 0.40f;
    _bubbleShadowView.layer.shadowRadius = 12.0;
    _bubbleShadowView.layer.shadowOffset = CGSizeMake(0.0, 4.0);
    [_bubbleTransformView addSubview:_bubbleShadowView];

    _bubbleClipView = [[UIView alloc] initWithFrame:CGRectZero];
    _bubbleClipView.userInteractionEnabled = NO;
    _bubbleClipView.clipsToBounds = YES;
    _bubbleClipView.layer.cornerCurve = kCACornerCurveContinuous;
    [_bubbleTransformView addSubview:_bubbleClipView];

    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    _bubbleBlurView = [[UIVisualEffectView alloc] initWithEffect:blur];
    _bubbleBlurView.userInteractionEnabled = NO;
    [_bubbleClipView addSubview:_bubbleBlurView];

    _bubbleDigits = [[YTKACECCRollingSpeedView alloc] initWithFontSize:13.5 weight:UIFontWeightSemibold];
    _bubbleDigits.textColor = UIColor.whiteColor;
    [_bubbleClipView addSubview:_bubbleDigits];

    _bubbleBorderView = [[UIView alloc] initWithFrame:CGRectZero];
    _bubbleBorderView.userInteractionEnabled = NO;
    _bubbleBorderView.backgroundColor = UIColor.clearColor;
    _bubbleBorderView.layer.cornerCurve = kCACornerCurveContinuous;
    _bubbleBorderView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    [_bubbleTransformView addSubview:_bubbleBorderView];
}

- (void)installGestures {
    _panRecognizer = [[YTKACECCSliderPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(handlePan:)];
    _panRecognizer.minimumNumberOfTouches = 1;
    _panRecognizer.maximumNumberOfTouches = 1;
    _panRecognizer.cancelsTouchesInView = YES;
    _panRecognizer.delaysTouchesBegan = NO;
    _panRecognizer.delaysTouchesEnded = NO;
    _panRecognizer.delegate = self;
    [self addGestureRecognizer:_panRecognizer];

    _doubleTapRecognizer = [[YTKACECCSliderTapGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleDoubleTap:)];
    _doubleTapRecognizer.numberOfTapsRequired = 2;
    _doubleTapRecognizer.cancelsTouchesInView = YES;
    _doubleTapRecognizer.delaysTouchesBegan = NO;
    _doubleTapRecognizer.delegate = self;
    [self addGestureRecognizer:_doubleTapRecognizer];

    _singleTapBlocker = [[YTKACECCSliderTapGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleSingleTap:)];
    _singleTapBlocker.numberOfTapsRequired = 1;
    _singleTapBlocker.cancelsTouchesInView = YES;
    _singleTapBlocker.delaysTouchesBegan = NO;
    _singleTapBlocker.delegate = self;
    [_singleTapBlocker requireGestureRecognizerToFail:_doubleTapRecognizer];
    [self addGestureRecognizer:_singleTapBlocker];
}

- (void)setupDisplayLink {
    YTKACECCDisplayLinkProxy *proxy = [[YTKACECCDisplayLinkProxy alloc]
        initWithTarget:self selector:@selector(displayLinkTick:)];
    _displayLink = [CADisplayLink displayLinkWithTarget:proxy selector:@selector(tick:)];
    if (@available(iOS 15.0, *)) {
        _displayLink.preferredFrameRateRange = CAFrameRateRangeMake(60.0f, 120.0f, 120.0f);
    }
    _displayLink.paused = YES;
    [_displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window == nil) {
        [self pauseAnimations];
        [self setInteractionActive:NO];
    } else if (fabs(_targetSpeed - _displaySpeed) >= kSettleEpsilon || _dragging) {
        [self wakeDisplayLink];
    }
}

- (void)pauseAnimations {
    _displayLink.paused = YES;
    _lastTimestamp = 0.0;
}

- (void)wakeDisplayLink {
    if (self.window == nil) return;
    if (_displayLink.paused) {
        _lastTimestamp = 0.0;
        _displayLink.paused = NO;
    }
}

- (void)configureForCapsuleSize:(CGSize)capsuleSize {
    const CGFloat w = fmax(36.0, round(capsuleSize.width));
    const CGFloat h = fmax(140.0, round(capsuleSize.height));
    if (fabs(_capsuleSize.width - w) < 0.5 && fabs(_capsuleSize.height - h) < 0.5) return;
    _capsuleSize = CGSizeMake(w, h);
    [self setNeedsLayout];
    [self layoutIfNeeded];
    [self renderCurrentState];
}

- (CGRect)capsuleRestFrame {
    const CGFloat w = _capsuleSize.width;
    const CGFloat h = _capsuleSize.height;
    return CGRectMake(round((CGRectGetWidth(self.bounds) - w) * 0.5),
                      round((CGRectGetHeight(self.bounds) - h) * 0.5), w, h);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self layoutCapsuleAndBubble];
    [self renderCurrentState];
}

- (void)layoutCapsuleAndBubble {
    const CGFloat rawScale = (self.window != nil && self.window.screen != nil)
        ? self.window.screen.scale : UIScreen.mainScreen.scale;
    const CGFloat onePixel = 1.0 / fmax(1.0, rawScale);

    const CGRect capsuleFrame = [self capsuleRestFrame];
    const CGFloat capW = CGRectGetWidth(capsuleFrame);
    const CGFloat capH = CGRectGetHeight(capsuleFrame);
    const CGFloat radius = YTKACECCCornerRadiusForWidth(capW);
    const CGRect localBounds = CGRectMake(0.0, 0.0, capW, capH);

    _capsuleTransformView.bounds = localBounds;
    _capsuleTransformView.center = CGPointMake(CGRectGetMidX(capsuleFrame), CGRectGetMidY(capsuleFrame));

    _shadowView.frame = localBounds;
    _shadowView.layer.shadowPath =
        [UIBezierPath bezierPathWithRoundedRect:localBounds cornerRadius:radius].CGPath;

    _clipView.frame = localBounds;
    _clipView.layer.cornerRadius = radius;
    _blurView.frame = localBounds;
    _whiteContentView.frame = localBounds;
    _darkContentView.frame = localBounds;

    _borderView.frame = localBounds;
    _borderView.layer.cornerRadius = radius;
    _borderView.layer.borderWidth = onePixel;

    const BOOL compact = (capW <= 40.0 || capH <= 164.0);
    const CGFloat iconSize = compact ? 18.0 : 20.0;
    const CGFloat fontSize = compact ? 10.5 : 11.0;
    const CGFloat bottomInset = compact ? 10.0 : 13.0;
    const CGFloat iconLabelGap = compact ? 2.5 : 3.5;

    if (fabs(_whiteDigits.font.pointSize - fontSize) > 0.1) {
        UIFont *targetFont = [UIFont monospacedDigitSystemFontOfSize:fontSize weight:UIFontWeightSemibold];
        _whiteDigits.font = targetFont;
        _darkDigits.font = targetFont;
    }

    const CGSize digitsSize = _whiteDigits.intrinsicContentSize;
    const CGFloat digitsY = round(capH - bottomInset - digitsSize.height);
    const CGRect digitsFrame = CGRectMake((capW - digitsSize.width) * 0.5, digitsY,
                                          digitsSize.width, digitsSize.height);
    const CGRect iconFrame = CGRectMake((capW - iconSize) * 0.5,
                                        round(digitsY - iconLabelGap - iconSize),
                                        iconSize, iconSize);
    _whiteIcon.frame = iconFrame;
    _darkIcon.frame = iconFrame;
    _whiteDigits.frame = digitsFrame;
    _darkDigits.frame = digitsFrame;

    const CGSize bubbleTextSize = _bubbleDigits.intrinsicContentSize;
    const CGFloat bubbleW = ceil(bubbleTextSize.width + 20.0);
    const CGFloat bubbleH = ceil(fmax(32.0, bubbleTextSize.height + 12.0));
    const CGFloat bubbleRadius = bubbleH * 0.5;
    const CGRect bubbleLocal = CGRectMake(0.0, 0.0, bubbleW, bubbleH);

    _bubbleTransformView.bounds = bubbleLocal;
    _bubbleShadowView.frame = bubbleLocal;
    _bubbleShadowView.layer.shadowPath =
        [UIBezierPath bezierPathWithRoundedRect:bubbleLocal cornerRadius:bubbleRadius].CGPath;
    _bubbleClipView.frame = bubbleLocal;
    _bubbleClipView.layer.cornerRadius = bubbleRadius;
    _bubbleBlurView.frame = bubbleLocal;
    _bubbleDigits.frame = CGRectMake((bubbleW - bubbleTextSize.width) * 0.5,
                                     (bubbleH - bubbleTextSize.height) * 0.5,
                                     bubbleTextSize.width, bubbleTextSize.height);
    _bubbleBorderView.frame = bubbleLocal;
    _bubbleBorderView.layer.cornerRadius = bubbleRadius;
    _bubbleBorderView.layer.borderWidth = onePixel;

    const CGFloat bubbleCenterX = CGRectGetMaxX(capsuleFrame) + kBubbleGap + bubbleW * 0.5;
    const CGFloat currentCenterY = _bubbleTransformView.center.y > 0.0
        ? _bubbleTransformView.center.y : CGRectGetMidY(capsuleFrame);
    _bubbleTransformView.center = CGPointMake(bubbleCenterX, currentCenterY);
}

- (CGRect)extendedHitRectInSelf {
    const CGRect capsule = [self capsuleRestFrame];
    const CGFloat desiredWidth = fmax(kHitContainerMinWidth, CGRectGetWidth(capsule) + 18.0);
    const CGFloat padX = (desiredWidth - CGRectGetWidth(capsule)) * 0.5;
    return CGRectInset(capsule, -padX, -kHitVerticalPadding);
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    (void)event;
    if (self.hidden || self.alpha < 0.05 || !self.userInteractionEnabled) return NO;
    return CGRectContainsPoint([self extendedHitRectInSelf], point);
}

- (BOOL)containsWindowPoint:(CGPoint)windowPoint {
    if (self.window == nil || self.hidden || self.alpha < 0.05 || !self.userInteractionEnabled) return NO;
    CGPoint local = [self convertPoint:windowPoint fromView:self.window];
    return CGRectContainsPoint([self extendedHitRectInSelf], local);
}

- (BOOL)containsTouch:(UITouch *)touch {
    if (touch == nil || self.window == nil || self.hidden || self.alpha < 0.05 || !self.userInteractionEnabled) {
        return NO;
    }
    if (touch.window != nil && touch.window != self.window) return NO;
    CGPoint local = [touch locationInView:self];
    return CGRectContainsPoint([self extendedHitRectInSelf], local);
}

- (void)displayLinkTick:(CADisplayLink *)link {
    CFTimeInterval dt = (_lastTimestamp > 0.0) ? (link.timestamp - _lastTimestamp) : (1.0 / 60.0);
    _lastTimestamp = link.timestamp;
    dt = fmin(0.05, fmax(0.001, dt));

    const double diff = _targetSpeed - _displaySpeed;
    if (fabs(diff) < kSettleEpsilon) {
        _displaySpeed = _targetSpeed;
        [self renderCurrentState];
        if (!_dragging) [self pauseAnimations];
        return;
    }

    const double easing = _dragging ? kEasingDrag : _activeEasing;
    const double factor = 1.0 - exp(-dt * easing);
    _displaySpeed += diff * factor;
    if (fabs(_targetSpeed - _displaySpeed) < kSettleEpsilon) _displaySpeed = _targetSpeed;
    [self renderCurrentState];
}

- (void)renderCurrentState {
    const CGFloat capW = _capsuleSize.width;
    const CGFloat capH = _capsuleSize.height;
    if (capW <= 0.0 || capH <= 0.0) return;

    const double clamped = YTKACECCClampSpeed(_displaySpeed);
    const CGFloat progress = (CGFloat)((clamped - kMinSpeed) / kSpeedSpan);
    const CGFloat fillHeight = progress * capH;
    const CGFloat fillTopY = capH - fillHeight;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _fillLayer.frame = CGRectMake(0.0, fillTopY, capW, fillHeight);
    _darkMaskLayer.frame = CGRectMake(0.0, fillTopY, capW, fillHeight);
    _whiteIcon.progress = progress;
    _darkIcon.progress = progress;
    _whiteDigits.speed = clamped;
    _darkDigits.speed = clamped;
    _bubbleDigits.speed = clamped;

    const CGRect restFrame = [self capsuleRestFrame];
    const CGFloat minY = CGRectGetMinY(restFrame) + capH * kBubbleMinFraction;
    const CGFloat maxY = CGRectGetMinY(restFrame) + capH * kBubbleMaxFraction;
    const CGFloat bubbleCenterY = fmin(maxY, fmax(minY, CGRectGetMinY(restFrame) + fillTopY));
    const CGFloat bubbleCenterX = CGRectGetMaxX(restFrame) + kBubbleGap +
        CGRectGetWidth(_bubbleTransformView.bounds) * 0.5;
    _bubbleTransformView.center = CGPointMake(bubbleCenterX, bubbleCenterY);
    [CATransaction commit];
}

- (void)setExternalSpeed:(double)speed {
    if (_dragging || CACurrentMediaTime() < _externalIgnoreUntil) return;
    const double snapped = YTKACECCSnapSpeed(speed);
    if (fabs(snapped - _targetSpeed) < 0.001) return;

    _targetSpeed = snapped;
    _currentSpeed = snapped;
    _activeEasing = kEasingTap;
    _lastHapticBucket = YTKACECCIntegerBucket(snapped);
    [self updateAccessibilityValue];

    if (self.hidden || self.alpha < 0.05 || self.window == nil) {
        _displaySpeed = snapped;
        [self renderCurrentState];
    } else {
        [self wakeDisplayLink];
    }
}

- (double)savedToggleSpeed {
    double stored = [NSUserDefaults.standardUserDefaults doubleForKey:kYTKACECCSliderLastRateKey];
    if (isfinite(stored) && stored >= kRememberThresholdSpeed && stored <= kMaxSpeed) {
        return YTKACECCSnapSpeed(stored);
    }
    return kDefaultToggleSpeed;
}

- (void)rememberSwipeSpeedIfEligible:(double)speed {
    if (speed >= kRememberThresholdSpeed && speed <= kMaxSpeed) {
        [NSUserDefaults.standardUserDefaults setDouble:speed forKey:kYTKACECCSliderLastRateKey];
    }
}

- (void)commitTargetSpeed:(double)speed fromSwipe:(BOOL)fromSwipe easing:(double)easing emitCallback:(BOOL)emitCallback {
    const double snapped = YTKACECCSnapSpeed(speed);
    const BOOL changed = fabs(snapped - _targetSpeed) >= 0.001;
    _targetSpeed = snapped;
    _currentSpeed = snapped;
    _activeEasing = easing;
    if (emitCallback) {
        _externalIgnoreUntil = CACurrentMediaTime() + kExternalIgnoreGrace;
    }

    if (fromSwipe && changed) {
        const int newBucket = YTKACECCIntegerBucket(snapped);
        if (newBucket != _lastHapticBucket) {
            _lastHapticBucket = newBucket;
            [_selectionFeedback selectionChanged];
            [_selectionFeedback prepare];
            [self pulseBubbleWithScale:1.12];
        }
    } else if (!fromSwipe) {
        _lastHapticBucket = YTKACECCIntegerBucket(snapped);
    }

    [self updateAccessibilityValue];
    [self wakeDisplayLink];

    if (emitCallback && self.onSpeedChanged != nil) {
        self.onSpeedChanged(snapped, fromSwipe);
    }
}

- (void)updateAccessibilityValue {
    self.accessibilityValue = [NSString stringWithFormat:@"%.2f\u00D7", _currentSpeed];
}

- (void)setInteractionActive:(BOOL)active {
    if (_interactionNotified == active) return;
    _interactionNotified = active;
    if (self.onInteractionChanged != nil) {
        self.onInteractionChanged(active);
    }
}

- (void)applyPressAndRubberBandTransform {
    const CGFloat capH = fmax(1.0, _capsuleSize.height);
    const CGFloat r = (CGFloat)tanh(fabs(_overscrollPoints) / kRubberBandDivisorPoints);
    const CGFloat scaleY = kPressScaleY * (1.0 + kRubberBandMaxExtraHeight * r);
    const CGFloat scaleX = kPressScaleX * (1.0 - kRubberBandMaxNarrowWidth * r);

    CGFloat ty = 0.0;
    if (_overscrollPoints > 0.0) {
        ty = -0.5 * capH * (scaleY - kPressScaleY);
    } else if (_overscrollPoints < 0.0) {
        ty = 0.5 * capH * (scaleY - kPressScaleY);
    }

    CGAffineTransform t = CGAffineTransformTranslate(CGAffineTransformIdentity, 0.0, ty);
    t = CGAffineTransformScale(t, scaleX, scaleY);
    _capsuleTransformView.transform = t;
}

- (void)animatePressIn {
    [UIView animateWithDuration:0.18 delay:0.0 usingSpringWithDamping:0.78 initialSpringVelocity:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{ [self applyPressAndRubberBandTransform]; } completion:nil];
}

- (void)animateReleaseSpring {
    [UIView animateWithDuration:0.42 delay:0.0 usingSpringWithDamping:0.68 initialSpringVelocity:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{ self->_capsuleTransformView.transform = CGAffineTransformIdentity; } completion:nil];
}

- (void)setBubbleVisible:(BOOL)visible {
    if (_bubbleVisible == visible) return;
    _bubbleVisible = visible;
    [UIView animateWithDuration:visible ? 0.16 : 0.18 delay:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState |
                                UIViewAnimationOptionCurveEaseOut |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self->_bubbleTransformView.alpha = visible ? 1.0 : 0.0;
        self->_bubbleTransformView.transform = visible
            ? CGAffineTransformIdentity
            : CGAffineTransformMakeScale(0.84, 0.84);
    } completion:nil];
}

- (void)pulseBubbleWithScale:(CGFloat)scale {
    if (!_bubbleVisible) return;
    [UIView animateWithDuration:0.10 delay:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState |
                                UIViewAnimationOptionCurveEaseOut |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self->_bubbleTransformView.transform = CGAffineTransformMakeScale(scale, scale);
    } completion:^(__unused BOOL finished) {
        if (!self->_bubbleVisible) return;
        [UIView animateWithDuration:0.20 delay:0.0 usingSpringWithDamping:0.62 initialSpringVelocity:0.0
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:^{ self->_bubbleTransformView.transform = CGAffineTransformIdentity; }
                         completion:nil];
    }];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    [self setInteractionActive:YES];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesEnded:touches withEvent:event];
    if (!_dragging) [self setInteractionActive:NO];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesCancelled:touches withEvent:event];
    if (!_dragging) [self setInteractionActive:NO];
}

- (void)handlePan:(YTKACECCSliderPanGestureRecognizer *)recognizer {
    const CGPoint location = [recognizer locationInView:self];

    switch (recognizer.state) {
        case UIGestureRecognizerStateBegan: {
            self.dragging = YES;
            _panStartX = location.x;
            _lastPanY = location.y;
            _fineMode = NO;
            _panInitialSpeed = _targetSpeed;
            _rawPanSpeed = _targetSpeed;
            _detentLockedAnchor = 0.0;
            _escapedDetentAnchor = 0.0;
            _overscrollPoints = 0.0;
            _lastHapticBucket = YTKACECCIntegerBucket(_targetSpeed);
            _activeEasing = kEasingDrag;
            [_selectionFeedback prepare];
            [_softDetentFeedback prepare];
            [self setInteractionActive:YES];
            [self animatePressIn];
            [self setBubbleVisible:YES];
            [self wakeDisplayLink];
            break;
        }

        case UIGestureRecognizerStateChanged: {
            const CGFloat offsetX = location.x - _panStartX;
            if (!_fineMode && offsetX > kFineModeEnterOffsetX) {
                _fineMode = YES;
                if (_detentLockedAnchor > 0.0) {
                    _rawPanSpeed = _targetSpeed;
                    _detentLockedAnchor = 0.0;
                }
                _escapedDetentAnchor = 0.0;
            } else if (_fineMode && offsetX < kFineModeExitOffsetX) {
                _fineMode = NO;
                _escapedDetentAnchor = YTKACECCNearestDetentAnchor(_rawPanSpeed);
            }

            const CGFloat dy = _lastPanY - location.y;
            _lastPanY = location.y;

            const CGFloat capH = fmax(1.0, _capsuleSize.height);
            const double sensitivity = _fineMode ? kFineModeSensitivity : 1.0;
            const double pointsToSpeed = (kSpeedSpan / capH) * sensitivity;

            if (_overscrollPoints > 0.0) {
                _overscrollPoints += dy;
                if (_overscrollPoints < 0.0) {
                    const double carry = _overscrollPoints;
                    _overscrollPoints = 0.0;
                    _rawPanSpeed += carry * pointsToSpeed;
                }
            } else if (_overscrollPoints < 0.0) {
                _overscrollPoints += dy;
                if (_overscrollPoints > 0.0) {
                    const double carry = _overscrollPoints;
                    _overscrollPoints = 0.0;
                    _rawPanSpeed += carry * pointsToSpeed;
                }
            } else {
                _rawPanSpeed += dy * pointsToSpeed;
            }

            if (_rawPanSpeed > kMaxSpeed) {
                _overscrollPoints += (CGFloat)((_rawPanSpeed - kMaxSpeed) / fmax(0.0001, pointsToSpeed));
                _rawPanSpeed = kMaxSpeed;
            } else if (_rawPanSpeed < kMinSpeed) {
                _overscrollPoints += (CGFloat)((_rawPanSpeed - kMinSpeed) / fmax(0.0001, pointsToSpeed));
                _rawPanSpeed = kMinSpeed;
            }

            _overscrollPoints = fmin(160.0, fmax(-160.0, _overscrollPoints));
            [self applyPressAndRubberBandTransform];

            double desiredSpeed = _rawPanSpeed;
            BOOL enteredHalfDetent = NO;

            if (_fineMode || fabs(_overscrollPoints) > 0.001) {
                _detentLockedAnchor = 0.0;
                _escapedDetentAnchor = 0.0;
            } else {
                const CGFloat velocityY = fabs([recognizer velocityInView:self].y);
                if (_escapedDetentAnchor > 0.0) {
                    const double clearDist =
                        YTKACECCDetentBreakawayRadius(_escapedDetentAnchor) + kDetentRearmMargin;
                    if (fabs(_rawPanSpeed - _escapedDetentAnchor) > clearDist) {
                        _escapedDetentAnchor = 0.0;
                    }
                }
                if (_detentLockedAnchor > 0.0) {
                    const double breakaway = YTKACECCDetentBreakawayRadius(_detentLockedAnchor);
                    if (fabs(_rawPanSpeed - _detentLockedAnchor) <= breakaway) {
                        desiredSpeed = _detentLockedAnchor;
                    } else {
                        _escapedDetentAnchor = _detentLockedAnchor;
                        _detentLockedAnchor = 0.0;
                        desiredSpeed = _rawPanSpeed;
                    }
                } else if (velocityY <= kDetentFlickBypassVelocity) {
                    const double candidate = YTKACECCNearestDetentAnchor(_rawPanSpeed);
                    if (candidate > 0.0 &&
                        fabs(candidate - _escapedDetentAnchor) > 0.01 &&
                        fabs(_rawPanSpeed - candidate) <= YTKACECCDetentCaptureRadius(candidate)) {
                        _detentLockedAnchor = candidate;
                        desiredSpeed = candidate;
                        enteredHalfDetent = !YTKACECCDetentIsInteger(candidate);
                    }
                }
            }

            if (enteredHalfDetent && fabs(YTKACECCSnapSpeed(desiredSpeed) - _targetSpeed) >= 0.001) {
                [_softDetentFeedback impactOccurredWithIntensity:0.45];
                [_softDetentFeedback prepare];
                [self pulseBubbleWithScale:1.06];
            }

            // Apply playback rate only on release to avoid playback stutter during drag.
            [self commitTargetSpeed:desiredSpeed fromSwipe:YES easing:kEasingDrag emitCallback:NO];
            break;
        }

        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            const BOOL committed = (recognizer.state == UIGestureRecognizerStateEnded);
            const double finalSpeed = _targetSpeed;
            self.dragging = NO;
            _fineMode = NO;
            _detentLockedAnchor = 0.0;
            _escapedDetentAnchor = 0.0;
            _overscrollPoints = 0.0;
            if (committed) {
                _externalIgnoreUntil = CACurrentMediaTime() + kExternalIgnoreGrace;
                [self rememberSwipeSpeedIfEligible:finalSpeed];
                if (fabs(finalSpeed - _panInitialSpeed) >= 0.001 && self.onSpeedChanged != nil) {
                    self.onSpeedChanged(finalSpeed, YES);
                }
            } else {
                _targetSpeed = _panInitialSpeed;
                _currentSpeed = _panInitialSpeed;
                _lastHapticBucket = YTKACECCIntegerBucket(_panInitialSpeed);
                _activeEasing = kEasingTap;
                [self updateAccessibilityValue];
            }
            [self setBubbleVisible:NO];
            [self animateReleaseSpring];
            [self setInteractionActive:NO];
            [self wakeDisplayLink];
            break;
        }

        default:
            break;
    }
}

- (void)handleDoubleTap:(YTKACECCSliderTapGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateEnded) return;
    const BOOL isAtOne = fabs(_targetSpeed - kMinSpeed) < 0.025;
    const double destination = isAtOne ? [self savedToggleSpeed] : kMinSpeed;
    [_impactFeedback prepare];
    [_impactFeedback impactOccurred];
    [self commitTargetSpeed:destination fromSwipe:NO easing:kEasingTap emitCallback:YES];
    [self setInteractionActive:NO];
}

- (void)handleSingleTap:(YTKACECCSliderTapGestureRecognizer *)recognizer {
    (void)recognizer;
    [self setInteractionActive:NO];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    (void)gestureRecognizer;
    (void)otherGestureRecognizer;
    return NO;
}

- (void)accessibilityIncrement {
    const double next = YTKACECCSnapSpeed(_targetSpeed + 0.05);
    [self rememberSwipeSpeedIfEligible:next];
    [self commitTargetSpeed:next fromSwipe:YES easing:kEasingTap emitCallback:YES];
}

- (void)accessibilityDecrement {
    const double prev = YTKACECCSnapSpeed(_targetSpeed - 0.05);
    [self rememberSwipeSpeedIfEligible:prev];
    [self commitTargetSpeed:prev fromSwipe:YES easing:kEasingTap emitCallback:YES];
}

@end

#pragma mark - YTKACE Integration Helpers

static const void *kYTKACECCSliderAssocKey = &kYTKACECCSliderAssocKey;
static const void *kYTKACECCSliderVisibleAssocKey = &kYTKACECCSliderVisibleAssocKey;
static NSHashTable<YTKACECCSliderView *> *gYTKACECCSliders;
static NSHashTable<UIView *> *gYTKACECCOverlays;
static NSInteger gYTKACECCActiveInteractions = 0;
static CFTimeInterval gYTKACECCLastTouchTime = 0.0;

static IMP OrigCCSliderResetAutoHide;
static IMP OrigCCSliderResetAutoHideAfterDelay;
static IMP OrigCCSliderBackgroundTap;

static void YTKACECCEnsureState(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gYTKACECCSliders = [NSHashTable weakObjectsHashTable];
        gYTKACECCOverlays = [NSHashTable weakObjectsHashTable];
        [NSNotificationCenter.defaultCenter addObserverForName:YTKACEPreferencesDidChangeNotification
                                                        object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *note) {
            NSString *key = note.userInfo[@"key"];
            if (key.length != 0 &&
                ![key isEqualToString:YTKACESpeedKey] &&
                ![key isEqualToString:kYTKACESpeedStyleKey]) {
                return;
            }
            for (UIView *overlay in gYTKACECCOverlays.allObjects) {
                [overlay setNeedsLayout];
            }
        }];
    });
}

static id _Nullable YTKACECCOverlayController(UIView * _Nullable view) {
    Class controllerClass = NSClassFromString(@"YTMainAppVideoPlayerOverlayViewController");
    if (controllerClass == Nil) return nil;
    for (UIResponder *responder = view; responder != nil; responder = responder.nextResponder) {
        if ([responder isKindOfClass:controllerClass]) return responder;
    }
    return nil;
}

static void YTKACECCStopAutoHide(id _Nullable controller) {
    SEL stopSel = NSSelectorFromString(@"stopPlayerControlsAutohideTimedAction");
    if (controller != nil && [controller respondsToSelector:stopSel]) {
        ((void (*)(id, SEL))objc_msgSend)(controller, stopSel);
    }
}

static void YTKACECCResetAutoHide(id _Nullable controller) {
    SEL resetSel = NSSelectorFromString(@"resetAutoHideTimer");
    if (controller != nil && [controller respondsToSelector:resetSel]) {
        ((void (*)(id, SEL))objc_msgSend)(controller, resetSel);
    }
}

static void YTKACECCCollectFullscreenButtons(UIView *view, NSMutableArray<UIView *> *found, int depth) {
    if (depth > 10 || view.hidden) return;
    NSString *identifier = view.accessibilityIdentifier;
    if ([identifier isEqualToString:@"id.player.watch.fullscreen.button"] ||
        [identifier isEqualToString:@"id.player.watch.exit_fullscreen.button"]) {
        [found addObject:view];
        return;
    }
    for (UIView *subview in view.subviews) {
        YTKACECCCollectFullscreenButtons(subview, found, depth + 1);
    }
}

static UIView * _Nullable YTKACECCFullscreenAnchor(UIView *root) {
    NSMutableArray<UIView *> *found = [NSMutableArray array];
    YTKACECCCollectFullscreenButtons(root, found, 0);
    for (UIView *view in found) {
        if (!view.hidden && view.alpha > 0.05 && view.window != nil && !CGRectIsEmpty(view.bounds)) {
            return view;
        }
    }
    return nil;
}

static BOOL YTKACECCKeepControlsVisible(void) {
    return YTKACEFeatureEnabled(@"YTKACE.Preference.Overlay.AlwaysShowControls");
}

static BOOL YTKACECCIsSpeedButton(UIView *view) {
    if (![view isKindOfClass:UIButton.class]) return NO;
    NSString *identifier = view.accessibilityIdentifier;
    return [identifier isEqualToString:@"YTKACE Slower"] ||
           [identifier isEqualToString:@"YTKACE Speed"] ||
           [identifier isEqualToString:@"YTKACE Faster"];
}

BOOL YTKACECCSliderStyle(void) {
    return [YTKACEPreferenceObject(kYTKACESpeedStyleKey) integerValue] == kYTKACESpeedStyleCCSlider;
}

BOOL YTKACECCSliderActive(void) {
    return YTKACEFeatureEnabled(YTKACESpeedKey) && YTKACECCSliderStyle();
}

BOOL YTKACECCSliderInteracting(void) {
    return gYTKACECCActiveInteractions > 0;
}

BOOL YTKACECCSliderRecentlyTouched(CFTimeInterval thresholdSeconds) {
    if (gYTKACECCActiveInteractions > 0) return YES;
    return (gYTKACECCLastTouchTime > 0.0) &&
           ((CACurrentMediaTime() - gYTKACECCLastTouchTime) < thresholdSeconds);
}

BOOL YTKACECCSliderContainsTouch(UITouch *touch) {
    if (touch == nil || !YTKACECCSliderActive()) return NO;
    YTKACECCEnsureState();
    for (YTKACECCSliderView *slider in gYTKACECCSliders.allObjects) {
        if ([slider containsTouch:touch]) return YES;
    }
    return NO;
}

BOOL YTKACECCSliderContainsWindowPoint(CGPoint windowPoint) {
    if (!YTKACECCSliderActive()) return NO;
    YTKACECCEnsureState();
    for (YTKACECCSliderView *slider in gYTKACECCSliders.allObjects) {
        if ([slider containsWindowPoint:windowPoint]) return YES;
    }
    return NO;
}

void YTKACECCSliderSyncRate(double rate) {
    if (!YTKACECCSliderActive()) return;
    YTKACECCEnsureState();
    for (YTKACECCSliderView *slider in gYTKACECCSliders.allObjects) {
        if (!slider.hidden && slider.window != nil) {
            [slider setExternalSpeed:rate];
        }
    }
}

static void YTKACECCApplyVisibility(YTKACECCSliderView *slider, BOOL visible, BOOL animated) {
    if (!YTKACECCSliderActive()) {
        slider.hidden = YES;
        slider.alpha = 0.0;
        slider.userInteractionEnabled = NO;
        [slider pauseAnimations];
        return;
    }
    if (visible) {
        slider.hidden = NO;
        [slider setExternalSpeed:YTKACECurrentPlaybackRate()];
    }
    slider.userInteractionEnabled = visible;
    if (!animated) {
        slider.alpha = visible ? 1.0 : 0.0;
        if (!visible) [slider pauseAnimations];
        return;
    }
    NSTimeInterval duration = [UIView inheritedAnimationDuration];
    if (duration <= 0.0 || duration > 1.0) duration = 0.20;
    [UIView animateWithDuration:duration delay:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState |
                                UIViewAnimationOptionCurveEaseInOut |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:^{ slider.alpha = visible ? 1.0 : 0.0; }
                     completion:^(BOOL finished) {
        if (finished && !visible && slider.alpha < 0.05) [slider pauseAnimations];
    }];
}

void YTKACECCSliderSetVisibleInOverlay(UIView *overlay, BOOL visible) {
    YTKACECCEnsureState();
    const BOOL effective = visible || YTKACECCKeepControlsVisible();
    objc_setAssociatedObject(overlay, kYTKACECCSliderVisibleAssocKey, @(effective),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    for (YTKACECCSliderView *slider in gYTKACECCSliders.allObjects) {
        UIView *owner = slider.superview;
        if (owner == overlay || (owner != nil && [owner isDescendantOfView:overlay]) ||
            (owner != nil && [overlay isDescendantOfView:owner])) {
            objc_setAssociatedObject(owner, kYTKACECCSliderVisibleAssocKey, @(effective),
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            YTKACECCApplyVisibility(slider, effective, YES);
        }
    }
}

static YTKACECCSliderView *YTKACECCSliderForOverlay(UIView *overlay) {
    YTKACECCEnsureState();
    YTKACECCSliderView *slider = objc_getAssociatedObject(overlay, kYTKACECCSliderAssocKey);
    if (slider != nil) {
        if (slider.superview != overlay) [overlay addSubview:slider];
        return slider;
    }

    slider = [[YTKACECCSliderView alloc] initWithFrame:CGRectZero];
    __weak UIView *weakOverlay = overlay;
    slider.onSpeedChanged = ^(double speed, BOOL fromSwipe) {
        (void)fromSwipe;
        YTKACEApplySpeedRateFromSlider(speed, weakOverlay);
    };
    slider.onInteractionChanged = ^(BOOL interacting) {
        gYTKACECCLastTouchTime = CACurrentMediaTime();
        if (interacting) {
            gYTKACECCActiveInteractions++;
            YTKACECCStopAutoHide(YTKACECCOverlayController(weakOverlay));
        } else {
            if (gYTKACECCActiveInteractions > 0) gYTKACECCActiveInteractions--;
            if (gYTKACECCActiveInteractions == 0) {
                YTKACECCResetAutoHide(YTKACECCOverlayController(weakOverlay));
            }
        }
    };

    NSNumber *tracked = objc_getAssociatedObject(overlay, kYTKACECCSliderVisibleAssocKey);
    const BOOL visible = YTKACECCKeepControlsVisible() ||
        (tracked != nil ? tracked.boolValue : (!overlay.hidden && overlay.alpha > 0.05));
    slider.alpha = visible ? 1.0 : 0.0;
    slider.userInteractionEnabled = visible;
    [slider setExternalSpeed:YTKACECurrentPlaybackRate()];
    [overlay addSubview:slider];

    objc_setAssociatedObject(overlay, kYTKACECCSliderAssocKey, slider, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [gYTKACECCSliders addObject:slider];
    [gYTKACECCOverlays addObject:overlay];
    return slider;
}

void YTKACECCSliderLayoutInOverlay(UIView *overlay, UIView *leftColumn) {
    YTKACECCEnsureState();
    [gYTKACECCOverlays addObject:overlay];

    if (!YTKACECCSliderActive()) {
        YTKACECCSliderView *existing = objc_getAssociatedObject(overlay, kYTKACECCSliderAssocKey);
        if (existing != nil) {
            YTKACECCApplyVisibility(existing, NO, NO);
            existing.hidden = YES;
        }
        return;
    }

    const CGRect bounds = overlay.bounds;
    if (CGRectIsEmpty(bounds)) return;

    YTKACECCSliderView *slider = YTKACECCSliderForOverlay(overlay);
    if (CGRectGetWidth(bounds) < 240.0 || CGRectGetHeight(bounds) < 170.0) {
        slider.hidden = YES;
        slider.userInteractionEnabled = NO;
        [slider pauseAnimations];
        return;
    }

    const CGRect safe = overlay.safeAreaLayoutGuide.layoutFrame;
    const CGFloat overlayH = CGRectGetHeight(bounds);
    const BOOL compactPlayer = (overlayH < 320.0);

    CGFloat top = compactPlayer ? fmax(CGRectGetMinY(safe), 0.0) + 18.0
                                : fmax(CGRectGetMinY(safe), 0.0) + 56.0;
    CGFloat bottom = compactPlayer ? fmin(CGRectGetMaxY(safe), overlayH) - 34.0
                                   : fmin(CGRectGetMaxY(safe), overlayH) - 60.0;

    if (!compactPlayer) {
        UIView *fullscreenBtn = YTKACECCFullscreenAnchor(overlay.superview ?: overlay);
        if (fullscreenBtn != nil) {
            const CGRect fsFrame = [fullscreenBtn convertRect:fullscreenBtn.bounds toView:overlay];
            if (CGRectGetMinY(fsFrame) > top + 120.0) {
                bottom = fmin(bottom, CGRectGetMinY(fsFrame) - 8.0);
            }
        }
    }

    const CGFloat room = fmax(0.0, bottom - top);
    CGFloat capsuleW = 44.0;
    CGFloat capsuleH = 192.0;
    if (compactPlayer || room < 204.0) {
        const CGFloat t = fmin(1.0, fmax(0.0, (room - 148.0) / (204.0 - 148.0)));
        capsuleW = round(38.0 + (44.0 - 38.0) * t);
        capsuleH = round(fmin(192.0, fmax(148.0, room)));
    }
    [slider configureForCapsuleSize:CGSizeMake(capsuleW, capsuleH)];

    CGFloat left = round(CGRectGetMinX(safe) + 12.0);
    if (leftColumn != nil && !leftColumn.hidden && leftColumn.alpha > 0.05 &&
        !CGRectIsEmpty(leftColumn.frame)) {
        CGFloat maxOtherRight = -CGFLOAT_MAX;
        for (UIView *item in leftColumn.subviews) {
            if (!item.hidden && !YTKACECCIsSpeedButton(item) && !CGRectIsEmpty(item.bounds)) {
                CGRect itemFrame = [item convertRect:item.bounds toView:overlay];
                if (CGRectGetMaxX(itemFrame) > maxOtherRight) maxOtherRight = CGRectGetMaxX(itemFrame);
            }
        }
        if (maxOtherRight > -CGFLOAT_MAX * 0.5) {
            left = fmax(left, round(maxOtherRight + 10.0));
        }
    }

    const CGFloat hitW = fmax(62.0, capsuleW + 18.0);
    const CGFloat capY = fmin(fmax(top, round(CGRectGetMidY(bounds) - capsuleH * 0.5)),
                              fmax(top, bottom - capsuleH));
    const CGRect targetFrame = CGRectMake(round(left - (hitW - capsuleW) * 0.5), capY, hitW, capsuleH);
    if (!CGRectEqualToRect(slider.frame, targetFrame)) {
        [UIView performWithoutAnimation:^{
            slider.frame = targetFrame;
            [slider layoutIfNeeded];
        }];
    }
    if (slider.superview == overlay && overlay.subviews.lastObject != slider) {
        [overlay bringSubviewToFront:slider];
    }

    NSNumber *tracked = objc_getAssociatedObject(overlay, kYTKACECCSliderVisibleAssocKey);
    const BOOL visible = YTKACECCKeepControlsVisible() ||
        (tracked != nil ? tracked.boolValue : (!overlay.hidden && overlay.alpha > 0.05));
    slider.hidden = NO;
    slider.userInteractionEnabled = visible;
    if (!slider.dragging && fabs(slider.alpha - (visible ? 1.0 : 0.0)) > 0.01) {
        YTKACECCApplyVisibility(slider, visible, NO);
    }
    if (visible && !slider.dragging) {
        [slider setExternalSpeed:YTKACECurrentPlaybackRate()];
    }
}

static void YTKACECCSliderResetAutoHide(id receiver, SEL selector) {
    if (YTKACECCSliderInteracting()) {
        YTKACECCStopAutoHide(receiver);
        return;
    }
    if (OrigCCSliderResetAutoHide != NULL) {
        ((void (*)(id, SEL))OrigCCSliderResetAutoHide)(receiver, selector);
    }
}

static void YTKACECCSliderResetAutoHideAfterDelay(id receiver, SEL selector, double delay) {
    if (YTKACECCSliderInteracting()) {
        YTKACECCStopAutoHide(receiver);
        return;
    }
    if (OrigCCSliderResetAutoHideAfterDelay != NULL) {
        ((void (*)(id, SEL, double))OrigCCSliderResetAutoHideAfterDelay)(receiver, selector, delay);
    }
}

static void YTKACECCSliderBackgroundTap(id receiver, SEL selector) {
    if (YTKACECCSliderActive() && YTKACECCSliderRecentlyTouched(0.25)) {
        return;
    }
    if (OrigCCSliderBackgroundTap != NULL) {
        ((void (*)(id, SEL))OrigCCSliderBackgroundTap)(receiver, selector);
    }
}

void YTKACECCSliderInstallAutoHideHooks(void) {
    NSString *overlayController = @"YTMainAppVideoPlayerOverlayViewController";
    YTKACEInstallInstanceHook(overlayController, @"resetAutoHideTimer",
                              (IMP)YTKACECCSliderResetAutoHide, &OrigCCSliderResetAutoHide);
    YTKACEInstallInstanceHook(overlayController, @"resetAutoHideTimerAfterDelay:",
                              (IMP)YTKACECCSliderResetAutoHideAfterDelay, &OrigCCSliderResetAutoHideAfterDelay);
    YTKACEInstallInstanceHook(overlayController, @"updateControlsVisibilityOnBackgroundTap",
                              (IMP)YTKACECCSliderBackgroundTap, &OrigCCSliderBackgroundTap);
}
