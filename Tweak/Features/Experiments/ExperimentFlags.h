#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// YouTube's on/off experiment flags (the BOOL getters on YTColdConfig,
// YTHotConfig and YTGlobalConfig), and the user's overrides of them.
// Overrides apply from the next launch.

// One entry per flag, sorted by name: @"key" (Class.selector), @"name",
// @"source" (Cold, Hot or Global), @"locked" (YTKACE uses it).
FOUNDATION_EXPORT NSArray<NSDictionary *> *YTKACEExperimentFlags(void);
// YouTube's own value for the flag, or nil when it can't be read yet.
FOUNDATION_EXPORT NSNumber * _Nullable YTKACEExperimentYouTubeValue(NSString *key);
FOUNDATION_EXPORT NSDictionary<NSString *, NSNumber *> *YTKACEExperimentOverrides(void);
// nil goes back to YouTube's value.
FOUNDATION_EXPORT void YTKACESetExperimentOverride(NSString *key, NSNumber * _Nullable value);
FOUNDATION_EXPORT void YTKACEResetExperimentOverrides(void);
// Overrides are switched off when YouTube fails to open twice in a row.
FOUNDATION_EXPORT BOOL YTKACEExperimentsPaused(void);
FOUNDATION_EXPORT void YTKACEResumeExperiments(void);
// Runs last, after every other YTKACE hook.
FOUNDATION_EXPORT void YTKACEInstallExperimentHooks(void);

NS_ASSUME_NONNULL_END
