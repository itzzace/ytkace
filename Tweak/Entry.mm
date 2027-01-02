#import "Features/Experiments/ExperimentFlags.h"
#import "Features/Interface/OpenLink.h"
void YTKACEInstallPlayerExtrasHooks(void);
#import "YTKACE.h"
#import "Features/Downloads/SABRDownloader.h"
#import "Features/Downloads/DownloadLog.h"
#import "Features/SponsorBlock/DeArrow.h"
#import "Features/Playback/YouTubeVolume.h"
#import "Runtime/Preferences.h"
#import "Settings/RestartPrompt.h"

#import <UIKit/UIKit.h>

#ifndef YTKACE_COMBINED_SABR
#define YTKACE_COMBINED_SABR 0
#endif

NSString * const YTKACEVersion = @YTKACE_VERSION_STRING;

static void YTKACEInstallModules(void) {
    YTKACEInstallSideloadCompatibilityHooks();
    YTKACEInstallCastCompatibilityHooks();
    YTKACEInstallAdsHooks();
    YTKACEInstallPromoHooks();
    YTKACEInstallSponsorBlockHooks();
    YTKACEInstallDeArrow();
    YTKACEInstallOLEDHooks();
    YTKACEInstallLowContrastHooks();
    YTKACEInstallStartupHooks();
    YTKACEInstallFontHooks();
    YTKACEInstallCommentGIFHooks();
    YTKACEInstallPremiumLogoHooks();
    YTKACEInstallBackgroundPlaybackHooks();
    YTKACEInstallSpeedHooks();
    YTKACEInstallLoopHooks();
    YTKACEInstallQualityButtonHooks();
    YTKACEInstallFullscreenHooks();
    YTKACEInstallPreviousNextSeekHooks();
    YTKACEInstallSponsorMenu();
    YTKACEInstallLinkCleaningHooks();
    YTKACEInstallHapticHooks();
    YTKACEInstallAutoplayHooks();
    YTKACEInstallCaptionHooks();
    YTKACEInstallAirPlayCaptionHooks();
    YTKACEInstallTranscriptHooks();
    YTKACEInstallSleepTimerHooks();
    YTKACEInstallPiPHooks();
    YTKACEInstallPlaybackFixHooks();
    YTKACEInstallDownloadHooks();
    YTKACESABRRestoreSeed();
    YTKACERestorePlayerRequest();
    YTKACEInstallPlaylistDownloaderHooks();
    YTKACEInstallFeedDownloadHooks();
    YTKACEInstallQueueHooks();
    YTKACEInstallGlobalDownloadMiniPlayer();
    YTKACEInstallDoubleTapHooks();
    YTKACEInstallVideoZoomHooks();
    YTKACEInstallShortsLimitHooks();
    YTKACEInstallShortsStartupHooks();
    YTKACEInstallShortsPinchHooks();
    YTKACEInstallShortsCommentsSwipeHooks();
    YTKACEInstallPiPCaptionsHooks();
    YTKACEInstallShortsPiPHooks();
    YTKACEInstallProgressBarHooks();
    YTKACEInstallStreamingHooks();
    YTKACEInstallHLSPlaybackHooks();
    YTKACEInstallTVPlaybackHooks();
    YTKACEInstallUpdateCheck();
    YTKACEInstallShortsHooks();
    YTKACEInstallShortsFeedFilterHooks();
    YTKACEInstallTabBarHooks();
    YTKACEInstallDuoTabBarHooks();
    YTKACEInstallDuoDeskPlayerHooks();
    YTKACEInstallDuoStatusBarHooks();
    YTKACEInstallNavigationBehaviorHooks();
    YTKACEInstallPlayerGestureHooks();
    YTKACEInstallYouTubeVolumeHooks();
    YTKACEInstallOverlayVisibilityHooks();
    YTKACEInstallContentVisibilityHooks();
    YTKACEInstallNavigationVisibilityHooks();
    YTKACEInstallMiscellaneousHooks();
    YTKACEInstallCopyCommentHooks();
    YTKACEInstallReplyLoadingHooks();
    YTKACEInstallProfilePictureHooks();
    YTKACEInstallPostImageSaverHooks();
    YTKACEInstallNativeShareHooks();
    YTKACEInstallReturnDislikeHooks();
    YTKACEInstallSettingsEntryHooks();
    YTKACEInstallNativeSettingsHooks();
    YTKACEInstallPlayerExtrasHooks();
    YTKACEWatchCopiedLinks();
    // Last, so it can tell which flags YTKACE already hooks.
    YTKACEInstallExperimentHooks();
}

__attribute__((constructor))
static void YTKACEEntryPoint(void) {
    @autoreleasepool {
        YTKACEClearDownloadLog();
        YTKACERegisterDefaults();
        YTKACEScheduleFirstLaunch();
        YTKACEInstallModules();
        YTKACERecordLaunchSettings();
    }
}
