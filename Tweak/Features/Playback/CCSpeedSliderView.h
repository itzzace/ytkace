#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

BOOL YTKACECCSliderStyle(void);
BOOL YTKACECCSliderActive(void);
BOOL YTKACECCSliderInteracting(void);
BOOL YTKACECCSliderRecentlyTouched(CFTimeInterval thresholdSeconds);
BOOL YTKACECCSliderContainsTouch(UITouch * _Nullable touch);
BOOL YTKACECCSliderContainsWindowPoint(CGPoint windowPoint);

void YTKACECCSliderLayoutInOverlay(UIView *overlay, UIView * _Nullable leftColumn);
void YTKACECCSliderSetVisibleInOverlay(UIView *overlay, BOOL visible);
void YTKACECCSliderSyncRate(double rate);
void YTKACECCSliderInstallAutoHideHooks(void);

NS_ASSUME_NONNULL_END
