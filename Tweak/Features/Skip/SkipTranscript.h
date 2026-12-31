#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/*
 * Fetches the Hungarian transcript of a video for the channel skip modules.
 *
 * Order:
 *   1. the active player's Hungarian caption track (timedtext),
 *   2. the InnerTube player response and its Hungarian caption track,
 *   3. the YouTube transcript panel (youtubei/v1/get_panel).
 *
 * The result is cached per video for 5 minutes. The completion is always
 * called on the main queue.
 *
 * Success: @{ @"ok": @YES, @"source": @"timedtext" | @"panel",
 *             @"cues": NSArray, @"title": NSString (optional) }
 * Failure: @{ @"ok": @NO, @"code": NSString }
 */

typedef void (^YTKACESkipTranscriptCompletion)(NSDictionary * _Nullable result);

FOUNDATION_EXPORT void YTKACESkipFetchTranscript(
    NSString *videoID,
    id _Nullable controller,
    YTKACESkipTranscriptCompletion completion);

NS_ASSUME_NONNULL_END
