#import <UIKit/UIKit.h>

// The Slider speed button style: a tall slider on the left of the player.
// Drag to set the speed, double tap to switch between 1x and the last one.
@interface YTKACESpeedSlider : UIControl
@property(nonatomic, assign) double rate;
@property(nonatomic, copy) void (^rateChosen)(double rate);
// The overlay's slider, made and placed, or hidden when the style is off.
+ (instancetype)sliderInOverlay:(UIView *)overlay shown:(BOOL)shown;
@end
