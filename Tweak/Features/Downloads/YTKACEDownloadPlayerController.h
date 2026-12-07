#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT CGFloat YTKACEDownloadProgressRatio(NSURL *URL);
FOUNDATION_EXPORT UIView *YTKACELibraryVideoView(void);

@class AVPlayer;
@class AVPlayerLayer;

extern NSNotificationName const YTKACEDownloadPlaybackDidChangeNotification;
extern NSNotificationName const YTKACEDownloadPlaybackDidStopNotification;
extern NSNotificationName const YTKACEDownloadSponsorDidSkipNotification;
extern NSNotificationName const YTKACEDownloadSponsorPromptNotification;
extern NSNotificationName const YTKACELibraryPiPDidChangeNotification;
extern NSNotificationName const YTKACELibraryFullPlayerWillShowNotification;
extern NSNotificationName const YTKACELibraryFullPlayerWillHideNotification;

@interface YTKACEDownloadPlaybackSession : NSObject

+ (instancetype)sharedSession;
+ (nullable instancetype)existingSession;

@property(nonatomic, strong, readonly) AVPlayer *player;
@property(nonatomic, copy, readonly, nullable) NSURL *currentURL;
@property(nonatomic, copy, readonly) NSArray<NSURL *> *playlist;
@property(nonatomic, assign, readonly) NSInteger currentIndex;
@property(nonatomic, assign) BOOL autoplayEnabled;
// Name shown over the queue, e.g. the playlist being played.
@property(nonatomic, copy, nullable) NSString *queueTitle;
@property(nonatomic, assign) BOOL gesturesEnabled;
// Repeating one item; kept for older callers, same as repeatMode == 2.
@property(nonatomic, assign) BOOL repeatEnabled;
// 0 off, 1 repeat the queue, 2 repeat the current item.
@property(nonatomic, assign) NSInteger repeatMode;
- (void)cycleRepeatMode;
@property(nonatomic, assign) BOOL pauseAtEnd;
@property(nonatomic, assign) float playbackRate;
@property(nonatomic, copy, readonly) NSArray<NSDictionary<NSString *, id> *> *sponsorSegments;
@property(nonatomic, copy, readonly, nullable) NSDictionary<NSString *, id> *promptedSegment;

- (void)loadURL:(NSURL *)URL
       playlist:(NSArray<NSURL *> *)playlist
          index:(NSInteger)index;
- (void)updatePlaylist:(NSArray<NSURL *> *)playlist;
- (void)play;
- (void)pause;
- (void)togglePlayback;
- (void)seekBy:(NSTimeInterval)seconds;
- (void)playNext;
- (void)playPrevious;
- (void)stop;
- (void)skipSegment:(NSDictionary<NSString *, id> *)segment;
- (void)seekToTime:(NSTimeInterval)seconds;

@end

@interface YTKACELibraryPiP : NSObject

+ (instancetype)sharedPiP;

@property(nonatomic, assign, readonly) BOOL active;
@property(nonatomic, assign) BOOL automatic;
@property(nonatomic, copy, nullable) void (^restoreHandler)(UIView * _Nullable owner);

- (void)useLayer:(AVPlayerLayer *)layer owner:(UIView *)owner;
- (BOOL)isUsingLayer:(AVPlayerLayer *)layer;
- (void)silenceOtherControllers;
- (void)start;
- (void)stop;

@end

@interface YTKACEDownloadPlayerController : UIViewController

- (instancetype)initWithSession:(YTKACEDownloadPlaybackSession *)session;
@property(nonatomic, copy, nullable) dispatch_block_t minimizeHandler;
@property(nonatomic, assign) CGRect sourceFrame;

@end

NS_ASSUME_NONNULL_END
