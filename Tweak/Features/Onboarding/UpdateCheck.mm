#import "../../YTKACE.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"
#import "../../UI/Notice.h"
#import "../Downloads/DownloadLog.h"

#import <UIKit/UIKit.h>

// Update Alerts: once a day, ask GitHub which release is the latest and say so
// when it's newer than this build. github.com/<repo>/releases/latest redirects
// to the newest tag, which avoids the API and its 60 requests an hour limit.

static NSString * const YTKACEUpdateAlertsKey = @"YTKACE.Preference.App.UpdateAlerts";
static NSString * const YTKACEUpdateLastCheckKey = @"YTKACE.State.UpdateLastCheck";
static NSString * const YTKACEUpdateShownVersionKey = @"YTKACE.State.UpdateShownVersion";
static NSString * const YTKACELatestReleaseURL = @"https://github.com/itzzace/ytkace/releases/latest";
static const NSTimeInterval YTKACEUpdateCheckInterval = 24.0 * 60.0 * 60.0;

static BOOL YTKACEUpdateCheckRunning;

static void YTKACEShowUpdateAlert(NSString *latest, NSURL *page, NSInteger attempt) {
    NSString *title = YTKACELocalized(@"Update Available");
    NSString *message = [NSString stringWithFormat:YTKACELocalized(@"YTKACE %@ is out. You have %@."),
                         latest, YTKACEVersion];
    BOOL shown = YTKACEShowYouTubeConfirmation(title, message, YTKACELocalized(@"View"), ^{
        [UIApplication.sharedApplication openURL:page options:@{} completionHandler:nil];
    });
    if (shown) {
        [NSUserDefaults.standardUserDefaults setObject:latest forKey:YTKACEUpdateShownVersionKey];
        YTKACEDebugLog(@"update", @"showed alert for %@", latest);
        return;
    }
    // YouTube's dialog isn't ready yet right after launch; try a few more times.
    if (attempt >= 5) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        YTKACEShowUpdateAlert(latest, page, attempt + 1);
    });
}

static void YTKACECheckForUpdate(void) {
    if (!YTKACEMasterEnabled() || !YTKACEFeatureEnabled(YTKACEUpdateAlertsKey) || YTKACEUpdateCheckRunning) return;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSDate *last = [defaults objectForKey:YTKACEUpdateLastCheckKey];
    if ([last isKindOfClass:NSDate.class] && -last.timeIntervalSinceNow < YTKACEUpdateCheckInterval) return;
    YTKACEUpdateCheckRunning = YES;

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:YTKACELatestReleaseURL]];
    request.HTTPMethod = @"HEAD";
    request.timeoutInterval = 15.0;
    [[NSURLSession.sharedSession dataTaskWithRequest:request
                                   completionHandler:^(__unused NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACEUpdateCheckRunning = NO;
            // The redirect lands on .../releases/tag/v1.2.3.
            NSURL *page = response.URL;
            NSString *tag = page.lastPathComponent;
            if (error != nil || ![page.path containsString:@"/releases/tag/"] || tag.length == 0) {
                YTKACEDebugLog(@"update", @"check failed: %@", error.localizedDescription ?: page.absoluteString);
                return;
            }
            [defaults setObject:NSDate.date forKey:YTKACEUpdateLastCheckKey];
            NSString *latest = [tag hasPrefix:@"v"] ? [tag substringFromIndex:1] : tag;
            BOOL newer = [latest compare:YTKACEVersion options:NSNumericSearch] == NSOrderedDescending;
            BOOL alreadyShown = [[defaults stringForKey:YTKACEUpdateShownVersionKey] isEqualToString:latest];
            YTKACEDebugLog(@"update", @"latest=%@ current=%@ newer=%d shown=%d", latest, YTKACEVersion, newer, alreadyShown);
            if (newer && !alreadyShown) YTKACEShowUpdateAlert(latest, page, 0);
        });
    }] resume];
}

void YTKACEInstallUpdateCheck(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
                                                        object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(__unused NSNotification *note) {
            // Give the home screen a moment before any alert.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ YTKACECheckForUpdate(); });
        }];
    });
}
