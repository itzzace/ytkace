#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const YTKACELanguageKey;

FOUNDATION_EXPORT NSString *YTKACELocalized(NSString *key);
FOUNDATION_EXPORT NSArray<NSString *> *YTKACEAvailableLanguages(void);
FOUNDATION_EXPORT NSString *YTKACELanguageDisplayName(NSString *code);
FOUNDATION_EXPORT void YTKACEResetLocalizationCache(void);
// YouTube's language code (hl) for the language YouTube's own UI is in.
FOUNDATION_EXPORT NSString *YTKACEYouTubeRequestLanguage(void);

NS_ASSUME_NONNULL_END
