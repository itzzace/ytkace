#import <UIKit/UIKit.h>

// Asks for a photo or GIF to use as the progress bar's dot, or removes the
// current one. done runs on the main thread after either.
void YTKACEChooseScrubberPicture(UIViewController *presenter, UIView *source, dispatch_block_t done);

// The chosen picture, or a GIF's first frame, for its settings row. nil when there is none.
UIImage *YTKACEScrubberPicturePreview(void);
