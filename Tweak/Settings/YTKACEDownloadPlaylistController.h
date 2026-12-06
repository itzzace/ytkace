#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@class YTKACEDownloadPlaylist;

FOUNDATION_EXPORT void YTKACEPromptForText(UIViewController *presenter, NSString *title,
                                           NSString *_Nullable text, NSString *actionTitle,
                                           void (^completion)(NSString *text));

// One saved playlist inside the Downloads tab: play, reorder, remove and add.
@interface YTKACEDownloadPlaylistController : UIViewController
- (instancetype)initWithPlaylist:(YTKACEDownloadPlaylist *)playlist;
@property(nonatomic, copy, nullable) void (^playHandler)(NSArray<NSURL *> *queue, NSInteger index,
                                                         NSString *title);
@property(nonatomic, copy, nullable) dispatch_block_t closeHandler;
@end

NS_ASSUME_NONNULL_END
