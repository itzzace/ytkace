#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Home Feed Length: Home stops loading more after the chosen number of pages.
// Pages are counted from the browse requests, and once the limit is reached the
// "load next page" continuations are removed wherever they sit in the response.

// Called for every Home browse request (fresh load or continuation).
FOUNDATION_EXPORT void YTKACEHomeFeedNoteRequest(NSString * _Nullable continuation);

// Called with a full browse response shown by a YTBrowseViewController.
FOUNDATION_EXPORT void YTKACEHomeFeedTrimResponse(id _Nullable controller, id _Nullable response);

// Where a feed controller sits: 1 = Home, 0 = not known yet, -1 = another feed.
// A page from a controller that is not known yet counts as Home only right after
// a Home request, so other feeds are never cut short.

// Finds that by walking up from a controller to the first one with a browse ID.
FOUNDATION_EXPORT NSInteger YTKACEHomeAncestorKind(id _Nullable controller);

// Called with a section list model as it is set up, extended or refreshed.
FOUNDATION_EXPORT void YTKACEHomeFeedTrimPage(id _Nullable model, NSInteger surfaceKind);

// Called with sections appended to a feed. Returns the sections to use.
FOUNDATION_EXPORT NSArray * _Nullable YTKACEHomeFeedTrimSections(NSArray * _Nullable sections,
                                                                 NSInteger surfaceKind);

// Called with a tabs model shown by a YTTabsViewController, which is how a
// refreshed Home arrives.
FOUNDATION_EXPORT void YTKACEHomeFeedTrimTabs(id _Nullable controller, id _Nullable model);

NS_ASSUME_NONNULL_END
