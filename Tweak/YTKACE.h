#import <Foundation/Foundation.h>

@class UIView;
@class CALayer;
@class UIImage;
@class UIColor;

NS_ASSUME_NONNULL_BEGIN

BOOL YTKACEOpenShortsSpeedSheet(UIView *_Nullable source);
void YTKACERouteSpeedMenuItem(id _Nullable renderers, id _Nullable actions, UIView *_Nullable view, id _Nullable responder);

FOUNDATION_EXPORT NSString * const YTKACEVersion;

void YTKACEInstallAdsHooks(void);
NSArray *YTKACEFilterAdSections(NSArray *sections);
BOOL YTKACESectionIsAllAds(id section);
void YTKACEInstallPromoHooks(void);
void YTKACEInstallSponsorBlockHooks(void);
void YTKACEInstallDownloadHooks(void);
void YTKACEInstallQueueHooks(void);
void YTKACEQueuePrepareMenuRenderers(id _Nullable renderers);
void YTKACEQueueWrapMenuActions(id _Nullable renderers, id _Nullable actions);
NSAttributedString *_Nullable YTKACEQueuePremiumText(NSAttributedString *_Nullable value);
BOOL YTKACEQueueHasItems(void);
BOOL YTKACEQueueOwnsCurrentVideo(void);
NSString * _Nullable YTKACELastVideoID(void);
void YTKACEInstallGlobalDownloadMiniPlayer(void);
void YTKACEInstallOLEDHooks(void);
void YTKACEInstallLowContrastHooks(void);
void YTKACEInstallStartupHooks(void);
void YTKACEInstallFontHooks(void);
void YTKACEInstallCommentGIFHooks(void);
void YTKACEInstallPremiumLogoHooks(void);
void YTKACEInstallBackgroundPlaybackHooks(void);
void YTKACEInstallPiPHooks(void);
void YTKACEInstallSpeedHooks(void);
double YTKACEStartPlaybackRate(void);
UIImage *YTKACESpeedButtonImage(BOOL plus);
void YTKACEInstallLoopHooks(void);
void YTKACEInstallQualityButtonHooks(void);
void YTKACEInstallFullscreenHooks(void);
void YTKACEInstallPreviousNextSeekHooks(void);
NSInteger YTKACEPreviousNextSeekSeconds(void);
void YTKACEInstallSponsorMenu(void);
void YTKACESponsorMovedForward(double time);
double YTKACESponsorActiveTime(void);
NSArray *YTKACESponsorActiveSegments(void);
void YTKACEInstallLinkCleaningHooks(void);
void YTKACEInstallHapticHooks(void);
void YTKACEInstallAutoplayHooks(void);
void YTKACEOpenPausedVideoActivated(id player);
void YTKACEFullscreenVideoActivated(id player);
void YTKACELoopVideoActivated(id player);
NSTimeInterval YTKACESecondsSinceTouch(void);
id _Nullable YTKACESponsorActiveController(void);
BOOL YTKACEQueueVideoIsLive(NSString * _Nullable videoID, id _Nullable player);
void YTKACEInstallCaptionHooks(void);
void YTKACEInstallAirPlayCaptionHooks(void);
void YTKACEInstallTranscriptHooks(void);
NSArray<NSDictionary *> *_Nullable YTKACEParseCaptionCues(NSData *data);
NSArray *_Nullable YTKACECaptionTracksForResponse(id playerResponse);
NSArray<NSDictionary *> *_Nullable YTKACECaptionChoicesForResponse(id playerResponse);
NSString *YTKACECaptionTrackLabel(id track);
NSString *_Nullable YTKACECaptionTrackLanguage(id track);
NSURL *_Nullable YTKACECaptionTrackURL(id track);
void YTKACEFetchCuesForURL(NSURL *_Nullable url,
                           void (^completion)(NSArray<NSDictionary *> *_Nullable cues));
void YTKACEFetchCaptionCues(id playerResponse,
                            void (^completion)(NSArray<NSDictionary *> *_Nullable cues,
                                               NSString *_Nullable language));
void YTKACECaptionsSnapshot(id player);
void YTKACECaptionsRestore(id player);
void YTKACEApplyPreferredCaptionLanguage(id player);
NSInteger YTKACECaptionsMode(void);
BOOL YTKACECaptionsChosen(id video);
void YTKACECaptionsVideoActivated(id player);
void YTKACEInstallSleepTimerHooks(void);
void YTKACEInstallDoubleTapHooks(void);
void YTKACEInstallVideoZoomHooks(void);
void YTKACEPauseYouTubePlayer(void);
void YTKACEConfigureTapToSeek(UIView *view);
void YTKACEInstallShortsLimitHooks(void);
void YTKACEInstallShortsStartupHooks(void);
void YTKACEInstallShortsPinchHooks(void);
void YTKACEInstallShortsCommentsSwipeHooks(void);
void YTKACEInstallPiPCaptionsHooks(void);
void YTKACEInstallShortsPiPHooks(void);
void YTKACESetShortsOverlayFullscreen(UIView *overlay, BOOL fullscreen);
void YTKACESetShortsElementsFullscreen(UIView *container, BOOL fullscreen);
UIView *YTKACEShortsContainerForView(UIView *view, UIView *fallbackRoot);
BOOL YTKACEShortsNewFullscreenActive(void);
void YTKACERefreshShortsDownloadButtons(void);
void YTKACERegisterFadedShortsContainer(UIView *container);
void YTKACEFadeShortsElement(UIView *element);
BOOL YTKACEShortsPivotShowBlocked(void);
void YTKACESetShortsNewFullscreen(UIView *_Nullable container, BOOL fullscreen);
BOOL YTKACEShortsLimitReached(void);
BOOL YTKACEPlayerIsShorts(id player);
NSInteger YTKACERealUserInterfaceIdiom(void);
void YTKACEInstallProgressBarHooks(void);
void YTKACEApplyProgressStyleToBar(UIView *bar);
UIImage *YTKACEProgressFillImage(CGFloat width, CGFloat height);
UIColor *YTKACEProgressScrubberTint(void);
void YTKACEInstallStreamingHooks(void);
void YTKACEInstallHLSPlaybackHooks(void);
void YTKACEInstallTVPlaybackHooks(void);
void YTKACEInstallUpdateCheck(void);
BOOL YTKACETVPlaybackEnabled(void);
void YTKACETVPrefetch(NSString * _Nullable videoID);
void YTKACETVHoldBegin(NSString * _Nullable videoID);
void YTKACETVHoldEnd(NSString * _Nullable videoID);
void YTKACETVOnCancel(id _Nullable task, dispatch_block_t _Nonnull block);
void YTKACETVFinishHeld(id _Nullable playbackData, BOOL (^ _Nonnull cancelled)(void),
                         void (^ _Nonnull deliver)(id _Nullable playbackData));
NSURLRequest * _Nullable YTKACETVRewriteStreamRequest(NSURLRequest * _Nullable request, NSData * _Nullable rawBody);
// The last video switched to TV Streams (nil if none) and how long ago, for logs.
NSString * _Nullable YTKACETVLastSwappedVideo(double * _Nullable secondsAgo);
NSInteger YTKACEPlaybackFixMode(void);
id _Nullable YTKACEHLSOriginalResponse(NSString * _Nullable videoID);
BOOL YTKACEHLSBeginFallback(NSString * _Nullable videoID, void (^ _Nonnull ready)(BOOL available));
// YES while a hidden player overlay is being resized: skip the work, it lays out again after.
BOOL YTKACEOverlayLayoutCanWait(UIView * _Nonnull overlay);
void YTKACEInstallShortsHooks(void);
void YTKACEInstallShortsFeedFilterHooks(void);
void YTKACEInstallSideloadCompatibilityHooks(void);
void YTKACEInstallCastCompatibilityHooks(void);
void YTKACEStartCastDiscovery(void);
void YTKACEInstallTabBarHooks(void);
void YTKACEInstallDuoTabBarHooks(void);
void YTKACEInstallDuoDeskPlayerHooks(void);
void YTKACEInstallDuoDeskPanelHooks(void);
// The laptop panel below the crease (CGRectNull for the crease hides it).
void YTKACEDuoDeskPanelUpdate(UIView *player, CGRect fold);
// Crops the laptop layout's picture to fill the half above the crease.
extern NSString * const YTKACEDuoDeskFillKey;
void YTKACEInstallDuoStatusBarHooks(void);
void YTKACERefreshPivotBarBackground(void);
BOOL YTKACELiquidGlassAvailable(void);
void YTKACEPrepareNativeMenu(UIView * _Nullable source);
void YTKACESetSheetRowImages(NSDictionary<NSString *, UIImage *> * _Nullable images);
UIImage * _Nullable YTKACESheetRowImage(NSString * _Nullable title);
NSInteger YTKACETabBarGlassMode(void);
BOOL YTKACETabBarOwnGlass(void);
BOOL YTKACEIsPivotBarView(UIView *view);
NSInteger YTKACEFrostedTabBarMode(void);
void YTKACEApplyTopNavigationGlass(UIView *container);
UIView *YTKACEMakeSettingsGlass(void);
void YTKACEInstallNavigationBehaviorHooks(void);
void YTKACEInstallPlayerGestureHooks(void);
void YTKACEInstallSettingsEntryHooks(void);
void YTKACEInstallNativeSettingsHooks(void);
void YTKACEInstallOverlayVisibilityHooks(void);
void YTKACEInstallContentVisibilityHooks(void);
void YTKACEInstallNavigationVisibilityHooks(void);
void YTKACEInstallMiscellaneousHooks(void);
void YTKACEInstallCopyCommentHooks(void);
void YTKACEInstallReplyLoadingHooks(void);
NSArray *YTKACEReplaceMisreadSections(NSArray *sections);
void YTKACEInstallProfilePictureHooks(void);
void YTKACEInstallPostImageSaverHooks(void);
void YTKACEInstallPlaylistDownloaderHooks(void);
BOOL YTKACEProductIdentifierMatches(NSString * _Nullable identifier);
BOOL YTKACEViewIsInsidePlayerOverlay(UIView *view);
void YTKACEHideProductSubtree(UIView *view);
BOOL YTKACEProductOverlayMatches(id overlay);
NSAttributedString * _Nullable YTKACESubtitleWithoutProductCount(id _Nullable node,
    NSAttributedString * _Nullable text);
void YTKACEInstallNativeShareHooks(void);
void YTKACEReturnDislikeConsiderView(UIView *view);
NSAttributedString *YTKACEDislikeMetaText(id node, NSAttributedString *value);
void YTKACEInstallReturnDislikeHooks(void);
void YTKACEProfileConsiderDisplayView(UIView *view, id node);
void YTKACEScheduleFirstLaunch(void);

NS_ASSUME_NONNULL_END
void YTKACEInstallPlaybackFixHooks(void);
BOOL YTKACEShouldBlockPlaybackHeartbeat(NSURL * _Nullable URL);
NSDictionary<NSString *, NSString *> * _Nullable YTKACESolveChallenges(NSString * _Nullable playerID,
    NSString * _Nullable playerJS, NSString * _Nonnull type, NSArray<NSString *> * _Nonnull challenges);
NSData * _Nonnull YTKACETVClientInfo(void);
NSString * _Nonnull YTKACETVUserAgentForResponse(id _Nullable response);
BOOL YTKACETVResponseSignedIn(id _Nullable response);
NSString * _Nullable YTKACEYouTubeAuthHeader(void);
NSDictionary<NSString *, NSString *> * _Nonnull YTKACETVHeaders(NSString * _Nullable visitor);
// Whether a TV fetch for this video is on a retry right now.
BOOL YTKACETVFetchRetrying(NSString * _Nonnull videoID);
void YTKACETVFetchPlayerResponse(NSString * _Nonnull videoID,
    void (^ _Nonnull completion)(id _Nullable response, NSString * _Nullable visitor, NSError * _Nullable error));
NSString * _Nonnull YTKACESolveURLParameterN(NSString * _Nullable playerID, NSString * _Nullable playerJS,
    NSString * _Nonnull URLString);
