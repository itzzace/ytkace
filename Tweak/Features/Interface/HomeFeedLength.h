#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Home Feed Length: Home stops loading more after the chosen number of pages.
// Pages are counted from the browse requests, and once the limit is reached the
// "load next page" continuations are removed wherever they sit in the response.

// Called for every Home browse request (fresh load or continuation).
FOUNDATION_EXPORT void YTKACEHomeFeedNoteRequest(NSString * _Nullable continuation);

// Called with a full browse response shown by a YTBrowseViewController.
FOUNDATION_EXPORT void YTKACEHomeFeedTrimResponse(id _Nullable controller, id _Nullable response);

// Called with a section list model as it is set up or extended.
FOUNDATION_EXPORT void YTKACEHomeFeedTrimPage(id _Nullable model, BOOL homeSurface, BOOL loadingMore);

// Called with sections appended to a feed. Returns the sections to use.
FOUNDATION_EXPORT NSArray * _Nullable YTKACEHomeFeedTrimSections(NSArray * _Nullable sections,
                                                                 BOOL homeSurface);

NS_ASSUME_NONNULL_END
