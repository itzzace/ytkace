#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Preferences.
FOUNDATION_EXPORT NSString * const YTKACEBalnaSkipEnabledKey;
FOUNDATION_EXPORT NSString * const YTKACEBalnaSkipSecondsKey;
FOUNDATION_EXPORT NSString * const YTKACERicsSkipEnabledKey;
FOUNDATION_EXPORT NSString * const YTKACERicsIntroFegyvertarsakKey;
FOUNDATION_EXPORT NSString * const YTKACERicsIntroRicsCastKey;
FOUNDATION_EXPORT NSString * const YTKACERicsIntroOtosKey;
FOUNDATION_EXPORT NSString * const YTKACERicsIntroVlogKey;

// Installs the preference observer. The player hooks live in SponsorHooks
// and call the two entry points below directly.
void YTKACEInstallChannelSkipHooks(void);

// Entry points used by SponsorHooks. Both run on the main queue.
void YTKACESkipVideoActivated(id controller, NSString *videoID);
void YTKACESkipVideoTimeChanged(id controller, double time);

// Shared player and overlay helpers for the two skip modules.
id _Nullable YTKACESkipValue(id _Nullable object, NSArray<NSString *> *names);
BOOL YTKACESkipBool(id _Nullable object, NSArray<NSString *> *names);
double YTKACESkipDouble(id _Nullable object, NSArray<NSString *> *names);
BOOL YTKACESkipIsAdShowing(id _Nullable controller);
BOOL YTKACESkipIsPlaying(id _Nullable controller);
double YTKACESkipCurrentTime(id _Nullable controller);
double YTKACESkipDuration(id _Nullable controller);
void YTKACESkipSeek(id _Nullable controller, double time);

void YTKACESkipShowUndoToast(NSString *title,
                             NSString *subtitle,
                             NSTimeInterval duration,
                             NSString *undoneSubtitle,
                             BOOL (^undoHandler)(void));
void YTKACESkipUpdateToastSubtitle(NSString *subtitle);
void YTKACESkipDismissToast(void);

NS_ASSUME_NONNULL_END
