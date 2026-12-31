#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/*
 * Native port of the shared transcript, trigger and intro-target logic of
 * BálnaSkip (Súlytalan) and RicsSkip (SecuRicsi).
 *
 * This file has no UIKit or player dependency so the parsing and target
 * selection can run on any queue and is easy to reason about.
 *
 * Cues are dictionaries shaped as:
 *   @{ @"start": NSNumber (seconds),
 *      @"duration": NSNumber (seconds),
 *      @"text": NSString,
 *      @"order": NSNumber (source index) }
 */

// BálnaSkip constants.
FOUNDATION_EXPORT NSString * const YTKACESkipBalnaTargetHandle;
FOUNDATION_EXPORT double const YTKACESkipBalnaDefaultSeconds;
FOUNDATION_EXPORT double const YTKACESkipBalnaSearchSeconds;

// RicsSkip constants.
FOUNDATION_EXPORT double const YTKACESkipRicsSearchSeconds;
FOUNDATION_EXPORT double const YTKACESkipRicsMinSkipSeconds;

// Text helpers.
NSString *YTKACESkipNormalizeText(NSString * _Nullable value);
NSString *YTKACESkipCleanCaptionText(NSString * _Nullable value);

// Transcript parsers. Timed text accepts a JSON3 string, legacy XML or srv3 XML.
NSArray<NSDictionary *> *YTKACESkipParseTimedText(id _Nullable raw);
NSArray<NSDictionary *> *YTKACESkipParsePanelTranscript(id _Nullable data,
                                                         double startOffset);

// BálnaSkip trigger detection.
NSDictionary * _Nullable YTKACESkipFindBalnaTrigger(
    NSArray<NSDictionary *> * _Nullable cues,
    double maxTime);
NSDictionary * _Nullable YTKACESkipFindBalnaPanelTrigger(
    NSArray<NSDictionary *> * _Nullable cues);
BOOL YTKACESkipIsTargetBalnaChannel(NSString * _Nullable handle,
                                    NSString * _Nullable channelId);
double YTKACESkipNormalizeBalnaSeconds(id _Nullable value);

// RicsSkip title classification, channel check and target selection.
NSString * _Nullable YTKACESkipClassifyTitle(NSString * _Nullable title);
NSString * _Nullable YTKACESkipClassifyChannelTitle(NSString * _Nullable title);
NSString * _Nullable YTKACESkipInferTypeFromTranscript(
    NSArray<NSDictionary *> * _Nullable cues);
double YTKACESkipDefaultIntroSeconds(NSString * _Nullable type);
double YTKACESkipNormalizeIntroSeconds(id _Nullable value, NSString * _Nullable type);
NSString * _Nullable YTKACESkipTypeLabel(NSString * _Nullable type);
BOOL YTKACESkipIsSponsorCue(NSString * _Nullable value);
BOOL YTKACESkipIsTargetRicsChannel(NSString * _Nullable handle,
                                   NSString * _Nullable author,
                                   NSString * _Nullable channelId);
NSDictionary * _Nullable YTKACESkipBuildFallbackTarget(NSString * _Nullable type,
                                                       double introSeconds);
NSDictionary * _Nullable YTKACESkipFindRicsSkipTarget(
    NSArray<NSDictionary *> * _Nullable cues,
    NSString * _Nullable forcedType,
    double introSeconds);

// Formatting used by the skip notices.
NSString *YTKACESkipFormatSeconds(double value);
NSString *YTKACESkipFormatClock(double value);

NS_ASSUME_NONNULL_END
