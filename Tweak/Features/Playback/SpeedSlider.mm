#import "SpeedSlider.h"

#import <objc/message.h>

static NSString * const YTKACESliderLastRateKey = @"YTKACE.Player.SliderLastRate";
static const double YTKACESliderMinimum = 0.25;
static const double YTKACESliderMaximum = 5.0;
static const CGFloat YTKACESliderWidth = 44.0;

// A speedometer whose needle follows the speed.
@interface YTKACESpeedGauge : UIView
@property(nonatomic, assign) CGFloat progress;
@end

@implementation YTKACESpeedGauge {
    CAShapeLayer *_track;
    CAShapeLayer *_needle;
}

- (void)setProgress:(CGFloat)progress {
    _progress = progress;
    if (_track == nil) {
        _track = [CAShapeLayer layer];
        _needle = [CAShapeLayer layer];
        for (CAShapeLayer *layer in @[_track, _needle]) {
            layer.fillColor = UIColor.clearColor.CGColor;
            layer.strokeColor = self.tintColor.CGColor;
            layer.lineWidth = 1.9;
            layer.lineCap = kCALineCapRound;
            [self.layer addSublayer:layer];
        }
        _track.opacity = 0.3;
    }
    const CGPoint center = CGPointMake(10.0, 10.8);
    const CGFloat start = -215.0 * M_PI / 180.0, sweep = 250.0 * M_PI / 180.0, angle = start + sweep * progress;
    _track.path = [UIBezierPath bezierPathWithArcCenter:center radius:8.6 startAngle:start
                                               endAngle:start + sweep clockwise:YES].CGPath;
    UIBezierPath *needle = [UIBezierPath bezierPathWithArcCenter:center radius:8.6 startAngle:start
                                                        endAngle:angle clockwise:YES];
    [needle moveToPoint:center];
    [needle addLineToPoint:CGPointMake(center.x + cos(angle) * 5.2, center.y + sin(angle) * 5.2)];
    _needle.path = needle.CGPath;
}

@end

static UIVisualEffectView *YTKACESliderBlur(CGFloat radius) {
    UIVisualEffectView *view = [[UIVisualEffectView alloc] initWithEffect:
        [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    view.layer.cornerRadius = radius;
    view.layer.cornerCurve = kCACornerCurveContinuous;
    view.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    view.layer.borderWidth = 1.0 / UIScreen.mainScreen.scale;
    view.clipsToBounds = YES;
    view.userInteractionEnabled = NO;
    return view;
}

static UILabel *YTKACESliderLabel(CGFloat size, UIColor *color) {
    UILabel *label = [UILabel new];
    label.textColor = color;
    label.textAlignment = NSTextAlignmentCenter;
    label.font = [UIFont monospacedDigitSystemFontOfSize:size weight:UIFontWeightSemibold];
    return label;
}

@implementation YTKACESpeedSlider {
    UIVisualEffectView *_body;
    // Shows the speed next to the finger during a drag.
    UIVisualEffectView *_bubble;
    UILabel *_bubbleLabel;
    UIView *_fill;
    // The icon and speed are drawn twice, white and black. The black ones sit
    // in the white fill, which clips them, so they change color as it rises.
    NSArray<YTKACESpeedGauge *> *_icons;
    NSArray<UILabel *> *_labels;
    UISelectionFeedbackGenerator *_feedback;
    CGPoint _start;
    CGFloat _lastY;
    // Where the finger is, which can be past either end.
    double _dragRate;
    double _startRate;
    BOOL _moved;
}

+ (instancetype)sliderInOverlay:(UIView *)overlay shown:(BOOL)shown {
    YTKACESpeedSlider *slider = nil;
    UIView *column = nil;
    for (UIView *view in overlay.subviews) {
        if ([view isKindOfClass:self]) slider = (YTKACESpeedSlider *)view;
        if ([NSStringFromClass(view.class) isEqualToString:@"YTKACEColumnStackView"] && !view.hidden) column = view;
    }
    if (slider == nil) {
        if (!shown) return nil;
        slider = [self new];
        [overlay addSubview:slider];
    }
    const CGRect safe = overlay.safeAreaLayoutGuide.layoutFrame;
    const CGFloat height = MIN(190.0, CGRectGetHeight(safe) - 106.0);
    slider.hidden = !shown || height < 90.0;
    if (slider.hidden || slider.tracking) return slider;
    // Right of the left column's buttons when there are any.
    const CGFloat x = column != nil ? CGRectGetMaxX(column.frame) + 8.0 : CGRectGetMinX(safe) + 12.0;
    slider.frame = CGRectMake(round(x), round(CGRectGetMidY(safe) - height * 0.5), YTKACESliderWidth, round(height));
    return slider;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self == nil) return nil;
    // Our other player buttons go by this name too: it fades them with YouTube's controls.
    self.accessibilityIdentifier = @"YTKACEOverlayControls";
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitAdjustable;
    self.accessibilityLabel = @"YTKACE Speed";
    _feedback = [UISelectionFeedbackGenerator new];

    _body = YTKACESliderBlur(18.0);
    _bubble = YTKACESliderBlur(16.0);
    _bubble.alpha = 0.0;
    _bubbleLabel = YTKACESliderLabel(13.5, UIColor.whiteColor);
    [_bubble.contentView addSubview:_bubbleLabel];
    _fill = [UIView new];
    _fill.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.95];
    _fill.clipsToBounds = YES;
    [self addSubview:_body];
    [self addSubview:_bubble];

    UIView *content = _body.contentView;
    NSMutableArray *icons = [NSMutableArray array], *labels = [NSMutableArray array];
    for (UIView *parent in @[content, _fill]) {
        UIColor *color = parent == _fill ? [UIColor colorWithWhite:0.1 alpha:1.0] : UIColor.whiteColor;
        YTKACESpeedGauge *icon = [YTKACESpeedGauge new];
        icon.tintColor = color;
        UILabel *label = YTKACESliderLabel(11.0, color);
        [parent addSubview:icon];
        [parent addSubview:label];
        [icons addObject:icon];
        [labels addObject:label];
    }
    [content addSubview:_fill];
    _icons = icons;
    _labels = labels;
    self.rate = 1.0;
    return self;
}

- (void)setRate:(double)rate {
    _rate = MIN(YTKACESliderMaximum, MAX(YTKACESliderMinimum, rate));
    self.accessibilityValue = [NSString stringWithFormat:@"%.2f×", _rate];
    for (UILabel *label in _labels) label.text = self.accessibilityValue;
    _bubbleLabel.text = self.accessibilityValue;
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    const CGSize size = self.bounds.size;
    const CGFloat progress = (_rate - YTKACESliderMinimum) / (YTKACESliderMaximum - YTKACESliderMinimum);
    const CGFloat top = size.height * (1.0 - progress);
    // bounds and center, not frame: the body is stretched while it's pressed.
    _body.bounds = self.bounds;
    _body.center = CGPointMake(size.width * 0.5, size.height * 0.5);
    _fill.frame = CGRectMake(0.0, top, size.width, size.height - top);
    for (NSUInteger index = 0; index < _labels.count; index++) {
        const CGFloat offset = index == 1 ? top : 0.0;
        _icons[index].progress = progress;
        _icons[index].frame = CGRectMake((size.width - 20.0) * 0.5, size.height - 45.0 - offset, 20.0, 20.0);
        _labels[index].frame = CGRectMake(0.0, size.height - 21.0 - offset, size.width, 14.0);
    }
    _bubble.bounds = CGRectMake(0.0, 0.0, 64.0, 32.0);
    _bubble.center = CGPointMake(size.width + 44.0, MIN(size.height * 0.88, MAX(size.height * 0.12, top)));
    _bubbleLabel.frame = _bubble.bounds;
}

// Pressed: a bit bigger. Pulled past an end: stretched that way.
- (void)setPressed:(BOOL)pressed pull:(CGFloat)pull {
    const CGFloat stretch = 0.085 * tanh(fabs(pull) / 54.0);
    CGAffineTransform transform = CGAffineTransformMakeTranslation(
        0.0, (pull > 0.0 ? -0.5 : 0.5) * stretch * CGRectGetHeight(self.bounds));
    transform = CGAffineTransformScale(transform, 1.055 - stretch * 0.5, 1.018 + stretch);
    _body.transform = pressed ? transform : CGAffineTransformIdentity;
}

- (void)finishTracking {
    [UIView animateWithDuration:0.42 delay:0.0 usingSpringWithDamping:0.68 initialSpringVelocity:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        [self setPressed:NO pull:0.0];
        self->_bubble.alpha = 0.0;
        [self layoutIfNeeded];
    } completion:nil];
    [self callPlayer:@"resetAutoHideTimer"];
}

// Wins over the player's own swipes, taps and holds under the slider.
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)recognizer {
    return NO;
}

- (void)callPlayer:(NSString *)name {
    SEL selector = NSSelectorFromString(name);
    for (UIResponder *responder = self; responder != nil; responder = responder.nextResponder) {
        if (![responder isKindOfClass:UIViewController.class] || ![responder respondsToSelector:selector]) continue;
        ((void (*)(id, SEL))objc_msgSend)(responder, selector);
        return;
    }
}

- (void)chooseRate:(double)rate {
    self.rate = rate;
    if (self.rateChosen != nil) self.rateChosen(self.rate);
}

- (BOOL)beginTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    _start = [touch locationInView:self];
    _lastY = _start.y;
    _startRate = _rate;
    _dragRate = _rate;
    _moved = NO;
    [_feedback prepare];
    [self callPlayer:@"stopPlayerControlsAutohideTimedAction"];
    return YES;
}

- (BOOL)continueTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    const CGPoint point = [touch locationInView:self];
    if (!_moved && fabs(point.y - _start.y) < 4.0) return YES;
    if (!_moved) {
        _moved = YES;
        [UIView animateWithDuration:0.16 animations:^{ self->_bubble.alpha = 1.0; }];
    }
    const double perPoint = (YTKACESliderMaximum - YTKACESliderMinimum) / MAX(1.0, CGRectGetHeight(self.bounds));
    // Sliding the finger to the right of the slider makes the same drag change less.
    const BOOL fine = point.x - _start.x > 44.0;
    _dragRate += (_lastY - point.y) * perPoint * (fine ? 0.36 : 1.0);
    _lastY = point.y;
    double rate = MIN(YTKACESliderMaximum, MAX(YTKACESliderMinimum, _dragRate));
    [self setPressed:YES pull:(_dragRate - rate) / perPoint];
    // Steps of 0.05 that catch on every half.
    const double half = round(rate * 2.0) / 2.0;
    rate = !fine && fabs(rate - half) < 0.07 ? half : round(rate * 20.0) / 20.0;
    const double before = _rate;
    self.rate = rate;
    if (_rate != before && fabs(_rate - half) < 0.01) [_feedback selectionChanged];
    return YES;
}

// The video only changes speed when the finger lifts, so it doesn't stutter during the drag.
- (void)endTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    if (_moved) {
        if (fabs(_rate - 1.0) > 0.01) [NSUserDefaults.standardUserDefaults setDouble:_rate forKey:YTKACESliderLastRateKey];
        [self chooseRate:_rate];
    } else if (touch.tapCount == 2) {
        const double last = [NSUserDefaults.standardUserDefaults doubleForKey:YTKACESliderLastRateKey];
        [self chooseRate:fabs(_rate - 1.0) > 0.01 ? 1.0 : last > 0.0 ? last : 2.0];
        [_feedback selectionChanged];
    }
    [self finishTracking];
}

- (void)cancelTrackingWithEvent:(UIEvent *)event {
    self.rate = _startRate;
    [self finishTracking];
}

- (void)accessibilityIncrement { [self chooseRate:_rate + 0.25]; }
- (void)accessibilityDecrement { [self chooseRate:_rate - 0.25]; }

@end
