#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Remembers the settings YouTube started with. Call once, at launch,
// after the hooks are in (installing them can pause Experiments).
FOUNDATION_EXPORT void YTKACERecordLaunchSettings(void);
// A setting that may need a restart changed on this page: if it does, ask to close YouTube
// once, when the user leaves YTKACE's settings.
FOUNDATION_EXPORT void YTKACEAskToRestartAfterLeaving(UIViewController *controller);

NS_ASSUME_NONNULL_END
