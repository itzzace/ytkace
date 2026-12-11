#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Settings key of the App Icon row. Nothing is stored under it: iOS keeps the icon choice.
FOUNDATION_EXPORT NSString *const YTKACEAppIconKey;

// Name of the icon in use, for the settings row.
FOUNDATION_EXPORT NSString *YTKACECurrentAppIconTitle(void);

// The usual choice sheet, listing the alternate icons YouTube ships (read from Info.plist) with
// each one's picture. `changed` runs once iOS has switched the icon.
FOUNDATION_EXPORT void YTKACEPresentAppIconMenu(UIViewController *presenter, void (^_Nullable changed)(void));

NS_ASSUME_NONNULL_END
