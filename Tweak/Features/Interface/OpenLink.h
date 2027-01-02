#import <UIKit/UIKit.h>

// Adds the hold-to-open-a-link gesture to the top bar's search button (once).
void YTKACEAttachOpenLink(UIView *searchButton);

// Opens a YouTube link inside this app (watch, playlist or channel), without
// going through iOS, which could hand it to another YouTube app.
void YTKACEOpenYouTubeLink(NSURL *URL, UIView *view);

// Opens a page inside this app by its browse ID, with the page's tab (params)
// and search text when it takes them.
BOOL YTKACEOpenBrowsePage(NSString *browseID, NSString *params, NSString *query, UIView *view);

// Offers to open a YouTube link copied before the app came to the front.
void YTKACEWatchCopiedLinks(void);
