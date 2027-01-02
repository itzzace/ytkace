#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Called when a browse page shows. Channel pages get a search button in their
// row of tabs, and their results pages get the search in the top bar.
void YTKACEChannelSearchPageAppeared(UIViewController *page);

// Called when YouTube sets up a page's top bar (YTHeaderView).
void YTKACEChannelSearchUpdateTopBar(UIView *header);

// Called for every browse request, its HTTP request and its response.
// They change channel searches and leave the rest alone.
void YTKACEPrepareChannelSearchRequest(id request);
// field is the header just set, or nil after the body was.
void YTKACEMatchChannelSearchHeaders(NSMutableURLRequest *request, NSString *_Nullable field);
NSData *_Nullable YTKACEChannelSearchResponse(NSData *_Nullable data);

NS_ASSUME_NONNULL_END
