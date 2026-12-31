#import "SkipCore.h"

#import <math.h>
#import <stdlib.h>
#import <string.h>

NSString * const YTKACESkipBalnaTargetHandle = @"sulytalanbalna";
double const YTKACESkipBalnaDefaultSeconds = 5.5;
double const YTKACESkipBalnaSearchSeconds = 300.0;
double const YTKACESkipRicsSearchSeconds = 180.0;
double const YTKACESkipRicsMinSkipSeconds = 0.75;

static double const YTKACESkipSpeechMergeGap = 1.0;
static double const YTKACESkipSignatureAfterSponsor = 4.0;
static double const YTKACESkipTargetLead = 0.15;
static double const YTKACESkipOpeningSignatureWindow = 12.0;
static double const YTKACESkipOpeningContinuationGap = 3.5;
static double const YTKACESkipRicsCastVoiceoverBaseline = 3.26;

#pragma mark - Regex helpers

static NSRegularExpression *YTKACESkipRegex(NSString *pattern, NSRegularExpressionOptions options) {
    return [NSRegularExpression regularExpressionWithPattern:pattern options:options error:NULL];
}

static BOOL YTKACESkipRegexMatches(NSRegularExpression *regex, NSString *text) {
    if (regex == nil || text.length == 0) return NO;
    return [regex firstMatchInString:text options:0 range:NSMakeRange(0, text.length)] != nil;
}

static BOOL YTKACESkipMatches(NSString *text, NSString *pattern) {
    if (text.length == 0) return NO;
    NSRegularExpression *regex = YTKACESkipRegex(pattern, 0);
    return YTKACESkipRegexMatches(regex, text);
}

#pragma mark - Text helpers

static NSString *YTKACESkipCollapseWhitespace(NSString *value) {
    NSArray<NSString *> *parts = [value componentsSeparatedByCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSMutableArray<NSString *> *words = [NSMutableArray array];
    for (NSString *part in parts) {
        if (part.length != 0) [words addObject:part];
    }
    return [words componentsJoinedByString:@" "];
}

NSString *YTKACESkipCleanCaptionText(NSString *value) {
    if (![value isKindOfClass:NSString.class] || value.length == 0) return @"";
    NSString *text = [value stringByReplacingOccurrencesOfString:@"<[^>]*>"
                                                      withString:@" "
                                                         options:NSRegularExpressionSearch
                                                           range:NSMakeRange(0, value.length)];
    static NSRegularExpression *entities;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        entities = YTKACESkipRegex(@"&(#x[0-9a-f]+|#[0-9]+|[a-z]+);",
                                   NSRegularExpressionCaseInsensitive);
    });
    NSDictionary<NSString *, NSString *> *named = @{
        @"amp": @"&", @"apos": @"'", @"gt": @">", @"lt": @"<",
        @"nbsp": @" ", @"quot": @"\""
    };
    NSMutableString *decoded = [NSMutableString stringWithCapacity:text.length];
    NSUInteger cursor = 0;
    while (cursor < text.length) {
        NSTextCheckingResult *match = [entities firstMatchInString:text options:0
                                                              range:NSMakeRange(cursor, text.length - cursor)];
        if (match == nil) break;
        NSRange range = match.range;
        [decoded appendString:[text substringWithRange:NSMakeRange(cursor, range.location - cursor)]];
        NSString *entity = [text substringWithRange:[match rangeAtIndex:1]];
        NSString *replacement = nil;
        if ([entity hasPrefix:@"#"]) {
            const BOOL hex = entity.length > 1 &&
                ([[entity substringWithRange:NSMakeRange(1, 1)] isEqualToString:@"x"] ||
                 [[entity substringWithRange:NSMakeRange(1, 1)] isEqualToString:@"X"]);
            NSString *digits = [entity substringFromIndex:hex ? 2 : 1];
            char *end = NULL;
            unsigned long codePoint = digits.length != 0
                ? strtoul(digits.UTF8String, &end, hex ? 16 : 10) : 0;
            if (digits.length != 0 && end != NULL && *end == '\0' &&
                codePoint > 0 && codePoint <= 0x10FFFF) {
                if (codePoint <= 0xFFFF) {
                    unichar unit = (unichar)codePoint;
                    replacement = [NSString stringWithCharacters:&unit length:1];
                } else {
                    uint32_t value = (uint32_t)codePoint - 0x10000;
                    unichar pair[2] = {
                        (unichar)(0xD800 + (value >> 10)),
                        (unichar)(0xDC00 + (value & 0x3FF))
                    };
                    replacement = [NSString stringWithCharacters:pair length:2];
                }
            }
        } else {
            replacement = named[entity.lowercaseString];
        }
        [decoded appendString:replacement ?: [text substringWithRange:range]];
        cursor = NSMaxRange(range);
    }
    if (cursor < text.length) [decoded appendString:[text substringFromIndex:cursor]];
    NSString *collapsed = YTKACESkipCollapseWhitespace(decoded);
    return [collapsed stringByReplacingOccurrencesOfString:@"\u00a0" withString:@" "];
}

static NSString *YTKACESkipStripAnnotations(NSString *value) {
    if (![value isKindOfClass:NSString.class] || value.length == 0) return @"";
    NSString *text = value;
    text = [text stringByReplacingOccurrencesOfString:@"<[^>]*>"
                                           withString:@" "
                                              options:NSRegularExpressionSearch
                                                range:NSMakeRange(0, text.length)];
    text = [text stringByReplacingOccurrencesOfString:@"\\[[^\\]]*\\]"
                                           withString:@" "
                                              options:NSRegularExpressionSearch
                                                range:NSMakeRange(0, text.length)];
    text = [text stringByReplacingOccurrencesOfString:@">>{2,}"
                                           withString:@" "
                                              options:NSRegularExpressionSearch
                                                range:NSMakeRange(0, text.length)];
    text = [text stringByReplacingOccurrencesOfString:@"\u00a0" withString:@" "];
    return YTKACESkipCollapseWhitespace(text);
}

NSString *YTKACESkipNormalizeText(NSString *value) {
    NSString *stripped = YTKACESkipStripAnnotations(value);
    if (stripped.length == 0) return @"";
    NSString *decomposed = stripped.decomposedStringWithCanonicalMapping.lowercaseString;
    NSMutableString *out = [NSMutableString stringWithCapacity:decomposed.length];
    BOOL pendingSpace = NO;
    for (NSUInteger index = 0; index < decomposed.length; index++) {
        unichar character = [decomposed characterAtIndex:index];
        if (character >= 0x0300 && character <= 0x036F) continue;
        const BOOL allowed = (character >= 'a' && character <= 'z') ||
                             (character >= '0' && character <= '9');
        if (allowed) {
            if (pendingSpace && out.length != 0) [out appendString:@" "];
            pendingSpace = NO;
            unichar buffer = character;
            [out appendString:[NSString stringWithCharacters:&buffer length:1]];
        } else {
            pendingSpace = YES;
        }
    }
    return out;
}

#pragma mark - Transcript parsers

static NSArray<NSDictionary *> *YTKACESkipSortedCues(NSArray<NSDictionary *> *cues) {
    return [cues sortedArrayWithOptions:NSSortStable usingComparator:
        ^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
            const double leftStart = [left[@"start"] doubleValue];
            const double rightStart = [right[@"start"] doubleValue];
            if (leftStart < rightStart) return NSOrderedAscending;
            if (leftStart > rightStart) return NSOrderedDescending;
            const NSInteger leftOrder = [left[@"order"] integerValue];
            const NSInteger rightOrder = [right[@"order"] integerValue];
            if (leftOrder < rightOrder) return NSOrderedAscending;
            if (leftOrder > rightOrder) return NSOrderedDescending;
            return NSOrderedSame;
        }];
}

static double YTKACESkipParseNumberString(NSString *value) {
    if (![value isKindOfClass:NSString.class] || value.length == 0) return NAN;
    NSString *trimmed = [value stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0) return NAN;
    NSScanner *scanner = [NSScanner scannerWithString:trimmed];
    double result = 0.0;
    if (![scanner scanDouble:&result] || !scanner.isAtEnd) return NAN;
    return result;
}

static NSDictionary<NSString *, NSString *> *YTKACESkipParseAttributes(NSString *raw) {
    static NSRegularExpression *regex;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        regex = YTKACESkipRegex(@"([a-zA-Z_:][-a-zA-Z0-9_:.]*)\\s*=\\s*\"([^\"]*)\"", 0);
    });
    NSMutableDictionary<NSString *, NSString *> *attributes = [NSMutableDictionary dictionary];
    for (NSTextCheckingResult *match in [regex matchesInString:raw options:0
                                                         range:NSMakeRange(0, raw.length)]) {
        if (match.numberOfRanges >= 3) {
            attributes[[raw substringWithRange:[match rangeAtIndex:1]]] =
                [raw substringWithRange:[match rangeAtIndex:2]];
        }
    }
    return attributes;
}

static NSArray<NSDictionary *> *YTKACESkipParseJSONTranscript(NSDictionary *root) {
    id events = [root isKindOfClass:NSDictionary.class] ? root[@"events"] : nil;
    if (![events isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<NSDictionary *> *cues = [NSMutableArray array];
    NSInteger order = 0;
    for (id event in (NSArray *)events) {
        if (![event isKindOfClass:NSDictionary.class]) continue;
        id segments = ((NSDictionary *)event)[@"segs"];
        if (![segments isKindOfClass:NSArray.class]) continue;
        NSMutableString *line = [NSMutableString string];
        for (id segment in (NSArray *)segments) {
            if (![segment isKindOfClass:NSDictionary.class]) continue;
            id utf8 = ((NSDictionary *)segment)[@"utf8"];
            if ([utf8 isKindOfClass:NSString.class]) [line appendString:utf8];
        }
        NSString *text = YTKACESkipCleanCaptionText(line);
        if (text.length == 0) continue;
        id startValue = ((NSDictionary *)event)[@"tStartMs"];
        if (![startValue isKindOfClass:NSNumber.class]) continue;
        const double start = [startValue doubleValue] / 1000.0;
        if (!isfinite(start)) continue;
        id durationValue = ((NSDictionary *)event)[@"dDurationMs"];
        double duration = [durationValue isKindOfClass:NSNumber.class]
            ? [durationValue doubleValue] / 1000.0 : NAN;
        if (!(isfinite(duration) && duration > 0.0)) duration = 0.01;
        [cues addObject:@{
            @"start": @(start),
            @"duration": @(duration),
            @"text": text,
            @"order": @(order++)
        }];
    }
    return cues;
}

static NSArray<NSDictionary *> *YTKACESkipParseSrv3Transcript(NSString *xml) {
    static NSRegularExpression *paragraphRegex;
    static NSRegularExpression *segmentRegex;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        paragraphRegex = YTKACESkipRegex(@"<p\\b([^>]*)>([\\s\\S]*?)</p>",
                                         NSRegularExpressionCaseInsensitive);
        segmentRegex = YTKACESkipRegex(@"<s\\b[^>]*>([\\s\\S]*?)</s>",
                                       NSRegularExpressionCaseInsensitive);
    });
    NSMutableArray<NSDictionary *> *cues = [NSMutableArray array];
    NSInteger order = 0;
    for (NSTextCheckingResult *paragraph in [paragraphRegex matchesInString:xml options:0
                                                                      range:NSMakeRange(0, xml.length)]) {
        if (paragraph.numberOfRanges < 3) continue;
        NSString *rawAttributes = [xml substringWithRange:[paragraph rangeAtIndex:1]];
        NSDictionary<NSString *, NSString *> *attributes = YTKACESkipParseAttributes(rawAttributes);
        NSString *time = attributes[@"t"];
        if (time == nil) continue;
        const double start = YTKACESkipParseNumberString(time) / 1000.0;
        if (!isfinite(start)) continue;
        NSString *durationAttribute = attributes[@"d"];
        double duration = durationAttribute == nil
            ? 0.01 : YTKACESkipParseNumberString(durationAttribute) / 1000.0;
        if (!(isfinite(duration) && duration > 0.0)) duration = 0.01;
        NSString *inner = [xml substringWithRange:[paragraph rangeAtIndex:2]];
        NSMutableString *text = [NSMutableString string];
        for (NSTextCheckingResult *segment in [segmentRegex matchesInString:inner options:0
                                                                      range:NSMakeRange(0, inner.length)]) {
            if (segment.numberOfRanges >= 2) {
                [text appendString:[inner substringWithRange:[segment rangeAtIndex:1]]];
            }
        }
        if ([[text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
                length] == 0) {
            text = [inner mutableCopy];
        }
        NSString *cleaned = YTKACESkipCleanCaptionText(text);
        if (cleaned.length == 0) continue;
        [cues addObject:@{
            @"start": @(start),
            @"duration": @(duration),
            @"text": cleaned,
            @"order": @(order++)
        }];
    }
    return cues;
}

static NSArray<NSDictionary *> *YTKACESkipParseLegacyTranscript(NSString *xml) {
    static NSRegularExpression *textRegex;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        textRegex = YTKACESkipRegex(@"<text\\b([^>]*)>([\\s\\S]*?)</text>",
                                    NSRegularExpressionCaseInsensitive);
    });
    NSMutableArray<NSDictionary *> *cues = [NSMutableArray array];
    NSInteger order = 0;
    for (NSTextCheckingResult *element in [textRegex matchesInString:xml options:0
                                                               range:NSMakeRange(0, xml.length)]) {
        if (element.numberOfRanges < 3) continue;
        NSDictionary<NSString *, NSString *> *attributes =
            YTKACESkipParseAttributes([xml substringWithRange:[element rangeAtIndex:1]]);
        NSString *startAttribute = attributes[@"start"];
        if (startAttribute == nil) continue;
        const double start = YTKACESkipParseNumberString(startAttribute);
        if (!isfinite(start)) continue;
        NSString *durationAttribute = attributes[@"dur"];
        double duration = durationAttribute == nil
            ? 0.01 : YTKACESkipParseNumberString(durationAttribute);
        if (!(isfinite(duration) && duration > 0.0)) duration = 0.01;
        NSString *text = YTKACESkipCleanCaptionText([xml substringWithRange:[element rangeAtIndex:2]]);
        if (text.length == 0) continue;
        [cues addObject:@{
            @"start": @(start),
            @"duration": @(duration),
            @"text": text,
            @"order": @(order++)
        }];
    }
    return cues;
}

NSArray<NSDictionary *> *YTKACESkipParseTimedText(id raw) {
    NSString *source = nil;
    if ([raw isKindOfClass:NSData.class]) {
        source = [[NSString alloc] initWithData:(NSData *)raw encoding:NSUTF8StringEncoding];
    } else if ([raw isKindOfClass:NSString.class]) {
        source = (NSString *)raw;
    }
    if (source.length == 0) return @[];
    NSString *trimmed = [source stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0) return @[];
    if ([trimmed hasPrefix:@"{"]) {
        NSData *data = [trimmed dataUsingEncoding:NSUTF8StringEncoding];
        id json = data != nil
            ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        if (![json isKindOfClass:NSDictionary.class]) return @[];
        return YTKACESkipParseJSONTranscript(json);
    }
    NSArray<NSDictionary *> *cues = YTKACESkipParseLegacyTranscript(source);
    if (cues.count == 0) cues = YTKACESkipParseSrv3Transcript(source);
    return YTKACESkipSortedCues(cues);
}

static void YTKACESkipCollectPanelSegments(id node, NSMutableArray *output) {
    if ([node isKindOfClass:NSDictionary.class]) {
        NSDictionary *dictionary = node;
        id segment = dictionary[@"transcriptSegmentViewModel"];
        if ([segment isKindOfClass:NSDictionary.class]) [output addObject:segment];
        for (id key in dictionary) YTKACESkipCollectPanelSegments(dictionary[key], output);
    } else if ([node isKindOfClass:NSArray.class]) {
        for (id child in (NSArray *)node) YTKACESkipCollectPanelSegments(child, output);
    }
}

static double YTKACESkipParseTimestamp(id value) {
    if (![value isKindOfClass:NSString.class]) return NAN;
    NSString *trimmed = [(NSString *)value stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0) return NAN;
    NSArray<NSString *> *parts = [trimmed componentsSeparatedByString:@":"];
    if (parts.count < 2 || parts.count > 3) return NAN;
    double total = 0.0;
    for (NSString *part in parts) {
        if (part.length == 0) return NAN;
        for (NSUInteger index = 0; index < part.length; index++) {
            unichar character = [part characterAtIndex:index];
            if (character < '0' || character > '9') return NAN;
        }
        total = total * 60.0 + [part doubleValue];
    }
    return total;
}

NSArray<NSDictionary *> *YTKACESkipParsePanelTranscript(id data, double startOffset) {
    id root = data;
    if ([data isKindOfClass:NSString.class]) {
        NSData *encoded = [(NSString *)data dataUsingEncoding:NSUTF8StringEncoding];
        root = encoded != nil
            ? [NSJSONSerialization JSONObjectWithData:encoded options:0 error:NULL] : nil;
    } else if ([data isKindOfClass:NSData.class]) {
        root = [NSJSONSerialization JSONObjectWithData:(NSData *)data options:0 error:NULL];
    }
    if (![root isKindOfClass:NSDictionary.class] && ![root isKindOfClass:NSArray.class]) return @[];
    NSMutableArray *segments = [NSMutableArray array];
    YTKACESkipCollectPanelSegments(root, segments);
    if (segments.count == 0) return @[];
    NSMutableArray<NSDictionary *> *cues = [NSMutableArray array];
    for (NSUInteger index = 0; index < segments.count; index++) {
        id candidate = segments[index];
        if (![candidate isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *segment = candidate;
        const double start = YTKACESkipParseTimestamp(segment[@"timestamp"]);
        if (!isfinite(start)) continue;
        NSString *text = YTKACESkipCleanCaptionText(segment[@"simpleText"]);
        if (text.length == 0) continue;
        double nextStart = NAN;
        if (index + 1 < segments.count && [segments[index + 1] isKindOfClass:NSDictionary.class]) {
            nextStart = YTKACESkipParseTimestamp(((NSDictionary *)segments[index + 1])[@"timestamp"]);
        }
        const double duration = (isfinite(nextStart) && nextStart > start)
            ? nextStart - start : 0.01;
        [cues addObject:@{
            @"start": @(start + startOffset),
            @"duration": @(duration),
            @"text": text,
            @"order": @(cues.count)
        }];
    }
    return cues;
}

#pragma mark - BálnaSkip

static NSUInteger YTKACESkipLevenshteinWithin(NSString *left, NSString *right,
                                               NSUInteger maxDistance) {
    if ([left isEqualToString:right]) return 0;
    const NSUInteger leftLength = left.length;
    const NSUInteger rightLength = right.length;
    const NSUInteger lengthDelta = leftLength > rightLength
        ? leftLength - rightLength : rightLength - leftLength;
    if (lengthDelta > maxDistance) return maxDistance + 1;
    if (leftLength == 0) return rightLength;
    if (rightLength == 0) return leftLength;
    unichar *leftChars = (unichar *)malloc(sizeof(unichar) * leftLength);
    unichar *rightChars = (unichar *)malloc(sizeof(unichar) * rightLength);
    NSUInteger *previous = (NSUInteger *)malloc(sizeof(NSUInteger) * (rightLength + 1));
    NSUInteger *current = (NSUInteger *)malloc(sizeof(NSUInteger) * (rightLength + 1));
    if (leftChars == NULL || rightChars == NULL || previous == NULL || current == NULL) {
        free(leftChars); free(rightChars); free(previous); free(current);
        return maxDistance + 1;
    }
    [left getCharacters:leftChars range:NSMakeRange(0, leftLength)];
    [right getCharacters:rightChars range:NSMakeRange(0, rightLength)];
    for (NSUInteger j = 0; j <= rightLength; j++) previous[j] = j;
    NSUInteger result = maxDistance + 1;
    for (NSUInteger i = 1; i <= leftLength; i++) {
        current[0] = i;
        NSUInteger rowMinimum = current[0];
        for (NSUInteger j = 1; j <= rightLength; j++) {
            const NSUInteger substitution = leftChars[i - 1] == rightChars[j - 1] ? 0 : 1;
            NSUInteger value = previous[j] + 1;
            if (current[j - 1] + 1 < value) value = current[j - 1] + 1;
            if (previous[j - 1] + substitution < value) value = previous[j - 1] + substitution;
            current[j] = value;
            if (value < rowMinimum) rowMinimum = value;
        }
        if (rowMinimum > maxDistance) {
            result = maxDistance + 1;
            goto done;
        }
        NSUInteger *swap = previous;
        previous = current;
        current = swap;
    }
    result = previous[rightLength];
done:
    free(leftChars); free(rightChars); free(previous); free(current);
    return result;
}

static BOOL YTKACESkipIsBalnaToken(NSString *token) {
    static NSSet<NSString *> *exact;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        exact = [NSSet setWithArray:@[@"balna", @"balla", @"bala", @"bal"]];
    });
    if ([exact containsObject:token]) return YES;
    if (token.length < 4) return NO;
    return YTKACESkipLevenshteinWithin(token, @"balna", 1) <= 1;
}

static BOOL YTKACESkipIsSulytalanToken(NSString *token) {
    static NSSet<NSString *> *exact;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        exact = [NSSet setWithArray:@[@"sulytalan", @"sujtalan"]];
    });
    if ([exact containsObject:token]) return YES;
    if (token.length < 7) return NO;
    return YTKACESkipLevenshteinWithin(token, @"sulytalan", 2) <= 2;
}

static BOOL YTKACESkipIsTailToken(NSString *token) {
    static NSSet<NSString *> *exact;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        exact = [NSSet setWithArray:@[
            @"vagy", @"fasz", @"faszt", @"faszom", @"faszod", @"faszos",
            @"bassz", @"bassza", @"basszam", @"geci", @"kurva"
        ]];
    });
    if ([exact containsObject:token]) return YES;
    return [token hasPrefix:@"fasz"] || [token hasPrefix:@"bassz"] ||
           [token hasPrefix:@"geci"];
}

static double YTKACESkipEstimateTriggerTime(NSDictionary *cue, NSUInteger charEnd) {
    const double cueStart = [cue[@"start"] doubleValue];
    const double cueDuration = [cue[@"duration"] doubleValue];
    const double speechLength = MAX(0.35, (double)charEnd / 12.0);
    const double duration = (isfinite(cueDuration) && cueDuration > 0.0)
        ? cueDuration : speechLength;
    const double offset = MAX(0.2, MIN(speechLength, duration));
    return cueStart + offset;
}

NSDictionary *YTKACESkipFindBalnaTrigger(NSArray<NSDictionary *> *cues, double maxTime) {
    if (![cues isKindOfClass:NSArray.class] || cues.count == 0) return nil;
    static const NSInteger maxTokenGap = 7;
    static const double maxPhraseSeconds = 12.0;

    NSMutableArray<NSDictionary *> *tokens = [NSMutableArray array];
    for (NSUInteger cueIndex = 0; cueIndex < cues.count; cueIndex++) {
        NSDictionary *cue = cues[cueIndex];
        if (![cue isKindOfClass:NSDictionary.class]) continue;
        const double cueStart = [cue[@"start"] doubleValue];
        if (!isfinite(cueStart) || cueStart > maxTime) continue;
        NSString *normalized = YTKACESkipNormalizeText(cue[@"text"]);
        if (normalized.length == 0) continue;
        const double cueDuration = [cue[@"duration"] doubleValue];
        NSUInteger cursor = 0;
        for (NSString *word in [normalized componentsSeparatedByString:@" "]) {
            if (word.length == 0) continue;
            NSRange searchRange = NSMakeRange(cursor, normalized.length - cursor);
            NSRange wordRange = [normalized rangeOfString:word options:0 range:searchRange];
            if (wordRange.location == NSNotFound) continue;
            cursor = NSMaxRange(wordRange);
            [tokens addObject:@{
                @"word": word,
                @"cueIndex": @(cueIndex),
                @"cueStart": @(cueStart),
                @"cueDuration": @(cueDuration),
                @"charEnd": @(cursor)
            }];
        }
    }
    if (tokens.count == 0) return nil;

    for (NSUInteger i = 0; i < tokens.count; i++) {
        NSDictionary *first = tokens[i];
        NSString *firstWord = first[@"word"];
        if (!YTKACESkipIsBalnaToken(firstWord)) continue;
        const NSUInteger lastBalnaIndex = MIN(tokens.count - 1, i + (NSUInteger)maxTokenGap);
        for (NSUInteger j = i + 1; j <= lastBalnaIndex; j++) {
            NSDictionary *middle = tokens[j];
            NSString *middleWord = middle[@"word"];
            if (!YTKACESkipIsSulytalanToken(middleWord)) continue;
            const double firstStart = [first[@"cueStart"] doubleValue];
            if ([middle[@"cueStart"] doubleValue] - firstStart > maxPhraseSeconds) break;
            const NSUInteger lastTailIndex = MIN(tokens.count - 1, j + (NSUInteger)maxTokenGap);
            for (NSUInteger k = j + 1; k <= lastTailIndex; k++) {
                NSDictionary *tail = tokens[k];
                NSString *tailWord = tail[@"word"];
                if (!YTKACESkipIsTailToken(tailWord)) continue;
                if ([tail[@"cueStart"] doubleValue] - firstStart > maxPhraseSeconds) break;
                NSDictionary *finalCue = cues[[tail[@"cueIndex"] unsignedIntegerValue]];
                if (![finalCue isKindOfClass:NSDictionary.class]) continue;
                if ([finalCue[@"start"] doubleValue] > maxTime) continue;
                const double triggerTime =
                    YTKACESkipEstimateTriggerTime(finalCue, [tail[@"charEnd"] unsignedIntegerValue]);
                const BOOL exactBalna = [firstWord isEqualToString:@"balna"] ||
                                        [firstWord isEqualToString:@"balla"];
                const BOOL exactSulytalan = [middleWord isEqualToString:@"sulytalan"] ||
                                            [middleWord isEqualToString:@"sujtalan"];
                const BOOL isVagy = [tailWord isEqualToString:@"vagy"];
                double confidence = 0.8 + (exactBalna ? 0.1 : 0.0) +
                                    (exactSulytalan ? 0.05 : 0.0) + (isVagy ? 0.05 : 0.0);
                NSMutableArray<NSString *> *words = [NSMutableArray array];
                for (NSUInteger index = i; index <= k; index++) {
                    [words addObject:tokens[index][@"word"]];
                }
                const double finalStart = [finalCue[@"start"] doubleValue];
                const double finalDuration = [finalCue[@"duration"] doubleValue];
                return @{
                    @"matchedText": [words componentsJoinedByString:@" "],
                    @"triggerTime": @(round(triggerTime * 1000.0) / 1000.0),
                    @"finalCueStart": @(finalStart),
                    @"finalCueEnd": @(finalStart + finalDuration),
                    @"firstCueStart": @(firstStart),
                    @"firstCharStart": @([first[@"charEnd"] unsignedIntegerValue] - firstWord.length),
                    @"lastWord": tailWord,
                    @"confidence": @(round(confidence * 1000.0) / 1000.0)
                };
            }
        }
    }
    return nil;
}

NSDictionary *YTKACESkipFindBalnaPanelTrigger(NSArray<NSDictionary *> *cues) {
    NSDictionary *trigger = YTKACESkipFindBalnaTrigger(cues, YTKACESkipBalnaSearchSeconds);
    if (trigger == nil) return nil;
    NSMutableDictionary *adjusted = [trigger mutableCopy];
    const double firstCueStart = [trigger[@"firstCueStart"] doubleValue];
    const double finalCueStart = [trigger[@"finalCueStart"] doubleValue];
    const NSUInteger firstCharStart = [trigger[@"firstCharStart"] unsignedIntegerValue];
    const double pauseBias = (firstCueStart == finalCueStart &&
                              firstCharStart > 0 && firstCharStart <= 12) ? 1.0 : 0.0;
    const double bias = 0.5 + pauseBias;
    const double triggerTime = [trigger[@"triggerTime"] doubleValue];
    adjusted[@"triggerTime"] = @(round((triggerTime + bias) * 1000.0) / 1000.0);
    adjusted[@"timingBiasSeconds"] = @(bias);
    adjusted[@"timingSource"] = @"panel";
    return adjusted;
}

BOOL YTKACESkipIsTargetBalnaChannel(NSString *handle, NSString *channelId) {
    static NSString * const targetChannelID = @"UCJ1iwRdRH6GgT8l_oNd02ag";
    if ([channelId isKindOfClass:NSString.class] && channelId.length != 0) {
        return [channelId isEqualToString:targetChannelID];
    }
    if (![handle isKindOfClass:NSString.class] || handle.length == 0) return NO;
    NSString *token = [YTKACESkipNormalizeText(handle)
        stringByReplacingOccurrencesOfString:@" " withString:@""];
    return [token isEqualToString:YTKACESkipBalnaTargetHandle];
}

double YTKACESkipNormalizeBalnaSeconds(id value) {
    const double number = [value isKindOfClass:NSNumber.class]
        ? [value doubleValue]
        : ([value isKindOfClass:NSString.class] ? YTKACESkipParseNumberString(value) : NAN);
    if (!isfinite(number) || number < 1.0 || number > 60.0) {
        return YTKACESkipBalnaDefaultSeconds;
    }
    return round(number * 10.0) / 10.0;
}

#pragma mark - RicsSkip

static NSString * const YTKACESkipRicsCastType = @"ricsast";

static NSArray<NSRegularExpression *> *YTKACESkipSponsorRegexes(void) {
    static NSArray<NSRegularExpression *> *regexes;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSArray<NSString *> *patterns = @[
            @"\\baz adas\\b", @"\\btamogat", @"\\bszponzor", @"\\breklam",
            @"\\bkedvezmen", @"\\bkupon", @"\\bwebshop", @"\\bpatreon",
            @"\\bcsatornatagsag", @"\\bhangfoglalo", @"\\bko?nyvbagoly",
            @"\\blink a leirasban\\b"
        ];
        NSMutableArray<NSRegularExpression *> *built = [NSMutableArray array];
        for (NSString *pattern in patterns) {
            NSRegularExpression *regex = YTKACESkipRegex(pattern, 0);
            if (regex != nil) [built addObject:regex];
        }
        regexes = built;
    });
    return regexes;
}

double YTKACESkipDefaultIntroSeconds(NSString *type) {
    if ([type isEqualToString:@"fegyvertarsak"]) return 7.0;
    if ([type isEqualToString:YTKACESkipRicsCastType]) return 18.0;
    if ([type isEqualToString:@"otos"]) return 16.0;
    if ([type isEqualToString:@"vlog"]) return 7.0;
    return 7.0;
}

NSString *YTKACESkipTypeLabel(NSString *type) {
    if ([type isEqualToString:@"fegyvertarsak"]) return @"Fegyvertársak";
    if ([type isEqualToString:YTKACESkipRicsCastType]) return @"Ric$Cast";
    if ([type isEqualToString:@"otos"]) return @"Adj egy ötöst";
    if ([type isEqualToString:@"vlog"]) return @"Vlog";
    return nil;
}

NSString *YTKACESkipClassifyTitle(NSString *title) {
    NSString *normalized = YTKACESkipNormalizeText(title);
    if (normalized.length == 0) return nil;
    NSString *compact = [normalized stringByReplacingOccurrencesOfString:@" " withString:@""];
    if ([compact hasPrefix:@"fegyvertarsak"]) return @"fegyvertarsak";
    if ([compact hasPrefix:@"riccast"] || [compact hasPrefix:@"ricscast"] ||
        [compact hasPrefix:@"richcast"] || [compact hasPrefix:@"ricsast"]) {
        return YTKACESkipRicsCastType;
    }
    if ([compact hasPrefix:@"adjegyotost"]) return @"otos";
    if ([compact hasPrefix:@"vlog"]) return @"vlog";
    if ([compact containsString:@"fegyvertarsak"]) return @"fegyvertarsak";
    if ([compact containsString:@"riccast"] || [compact containsString:@"ricscast"] ||
        [compact containsString:@"richcast"] || [compact containsString:@"ricsast"]) {
        return YTKACESkipRicsCastType;
    }
    if ([compact containsString:@"adjegyotost"]) return @"otos";
    if ([compact containsString:@"vlog"]) return @"vlog";
    return nil;
}

NSString *YTKACESkipClassifyChannelTitle(NSString *title) {
    NSString *type = YTKACESkipClassifyTitle(title);
    if (type != nil) return type;
    return YTKACESkipNormalizeText(title).length != 0 ? @"vlog" : nil;
}

NSString *YTKACESkipInferTypeFromTranscript(NSArray<NSDictionary *> *cues) {
    if (![cues isKindOfClass:NSArray.class] || cues.count == 0) return nil;
    NSMutableArray<NSString *> *texts = [NSMutableArray array];
    for (NSDictionary *cue in cues) {
        if (![cue isKindOfClass:NSDictionary.class]) continue;
        id startValue = cue[@"start"];
        if (![startValue isKindOfClass:NSNumber.class]) continue;
        if (!isfinite([startValue doubleValue]) || [startValue doubleValue] > 60.0) continue;
        NSString *text = YTKACESkipNormalizeText(cue[@"text"]);
        if (text.length != 0) [texts addObject:text];
    }
    NSString *joined = [texts componentsJoinedByString:@" "];
    if (joined.length == 0) return nil;
    if (YTKACESkipMatches(joined, @"\\bez itt az adj\\b") ||
        YTKACESkipMatches(joined, @"\\badj egy otost\\b")) {
        return @"otos";
    }
    if (YTKACESkipMatches(joined, @"\\bez itt a ric") ||
        YTKACESkipMatches(joined, @"\\bric(?:s)?cast\\b") ||
        YTKACESkipMatches(joined, @"\\brichcast\\b")) {
        return YTKACESkipRicsCastType;
    }
    if (YTKACESkipMatches(joined, @"\\bfegyvertarsak\\b")) return @"fegyvertarsak";
    if (YTKACESkipMatches(joined, @"\\bsze(?:n)?geto\\b") &&
        YTKACESkipMatches(joined, @"\\bvagyok\\b")) {
        return @"vlog";
    }
    if (YTKACESkipMatches(joined, @"\\bvlog\\b")) return @"vlog";
    return nil;
}

double YTKACESkipNormalizeIntroSeconds(id value, NSString *type) {
    const double fallback = YTKACESkipDefaultIntroSeconds(type);
    const double number = [value isKindOfClass:NSNumber.class]
        ? [value doubleValue]
        : ([value isKindOfClass:NSString.class]
            ? YTKACESkipParseNumberString(value)
            : ([value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : NAN));
    if (!isfinite(number) || number < 1.0 || number > 60.0) return fallback;
    return round(number * 10.0) / 10.0;
}

BOOL YTKACESkipIsSponsorCue(NSString *value) {
    NSString *normalized = YTKACESkipNormalizeText(value);
    if (normalized.length == 0) return NO;
    for (NSRegularExpression *regex in YTKACESkipSponsorRegexes()) {
        if (YTKACESkipRegexMatches(regex, normalized)) return YES;
    }
    return NO;
}

BOOL YTKACESkipIsTargetRicsChannel(NSString *handle, NSString *author, NSString *channelId) {
    static NSString * const targetChannelID = @"UCZ36_RcGsSUzRqeZeVZGpvg";
    if ([channelId isKindOfClass:NSString.class] && channelId.length != 0) {
        if ([channelId isEqualToString:targetChannelID]) return YES;
    }
    if ([handle isKindOfClass:NSString.class] && handle.length != 0) {
        NSString *token = [YTKACESkipNormalizeText(handle)
            stringByReplacingOccurrencesOfString:@" " withString:@""];
        if ([token isEqualToString:@"securicsi"] || [token isEqualToString:@"secusicsi"]) {
            return YES;
        }
    }
    if ([author isKindOfClass:NSString.class] && author.length != 0) {
        if ([YTKACESkipNormalizeText(author) isEqualToString:@"szenegeto richard"]) {
            return YES;
        }
    }
    return NO;
}

static double YTKACESkipRoundTime(double value) {
    return round(value * 100.0) / 100.0;
}

static double YTKACESkipCueDuration(NSDictionary *cue) {
    id durationValue = cue[@"duration"];
    const double duration = [durationValue isKindOfClass:NSNumber.class]
        ? [durationValue doubleValue] : NAN;
    return (isfinite(duration) && duration > 0.0) ? duration : 0.01;
}

NSDictionary *YTKACESkipBuildFallbackTarget(NSString *type, double introSeconds) {
    NSString *label = YTKACESkipTypeLabel(type);
    if (label == nil) return nil;
    const double seconds = YTKACESkipNormalizeIntroSeconds(@(introSeconds), type);
    return @{
        @"type": type,
        @"typeLabel": label,
        @"introSeconds": @(seconds),
        @"target": @(seconds),
        @"seekTime": @(seconds),
        @"anchorTime": [NSNull null],
        @"anchorText": [NSNull null],
        @"source": @"fallback",
        @"gapSeconds": [NSNull null],
        @"sponsorSkipped": @NO
    };
}

static NSMutableDictionary *YTKACESkipSignatureResult(NSDictionary *item,
                                                       NSString *source,
                                                       double target) {
    NSDictionary *cue = item[@"cue"];
    const double cueStart = [cue[@"start"] doubleValue];
    const double value = isfinite(target) ? target : cueStart;
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    result[@"target"] = @(value);
    result[@"seekTime"] = @(MAX(0.0, value - YTKACESkipTargetLead));
    result[@"anchorTime"] = @(cueStart);
    result[@"anchorText"] = cue[@"text"] ?: @"";
    result[@"source"] = source;
    result[@"gapSeconds"] = [NSNull null];
    return result;
}

static NSRegularExpression *YTKACESkipOpeningPattern(NSString *type) {
    static NSRegularExpression *fegyvertarsak;
    static NSRegularExpression *vlog;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fegyvertarsak = YTKACESkipRegex(
            @"\\b(?:fegyvertarsak|sziasztok|kezdo|hat ez|itt vagyunk)\\b", 0);
        vlog = YTKACESkipRegex(@"\\b(?:sziasztok|szenegeto|vagyok)\\b", 0);
    });
    if ([type isEqualToString:@"fegyvertarsak"]) return fegyvertarsak;
    if ([type isEqualToString:@"vlog"]) return vlog;
    return nil;
}

static NSRegularExpression *YTKACESkipTitleOnlyPattern(void) {
    static NSRegularExpression *regex;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        regex = YTKACESkipRegex(@"^fegyvertarsak(?: plusz)?(?: \\d{1,3})?$", 0);
    });
    return regex;
}

static BOOL YTKACESkipIsTitleOnlySignature(NSString *text) {
    return YTKACESkipRegexMatches(YTKACESkipTitleOnlyPattern(), text);
}

static NSArray<NSMutableDictionary *> *YTKACESkipSpeechIntervals(
    NSArray<NSDictionary *> *items) {
    NSMutableArray<NSMutableDictionary *> *intervals = [NSMutableArray array];
    for (NSDictionary *item in items) {
        NSDictionary *cue = item[@"cue"];
        const double start = [cue[@"start"] doubleValue];
        const double end = start + YTKACESkipCueDuration(cue);
        NSMutableDictionary *last = intervals.lastObject;
        if (last != nil && start - [last[@"end"] doubleValue] <= YTKACESkipSpeechMergeGap) {
            last[@"end"] = @(MAX([last[@"end"] doubleValue], end));
            [last[@"items"] addObject:item];
        } else {
            [intervals addObject:[@{
                @"start": @(start),
                @"end": @(end),
                @"items": [NSMutableArray arrayWithObject:item]
            } mutableCopy]];
        }
    }
    return intervals;
}

static NSDictionary *YTKACESkipFindSignatureInInterval(NSDictionary *interval,
                                                        NSRegularExpression *pattern) {
    const double intervalStart = [interval[@"start"] doubleValue];
    for (NSDictionary *item in interval[@"items"]) {
        if ([item[@"sponsor"] boolValue] ||
            YTKACESkipIsTitleOnlySignature(item[@"text"])) {
            continue;
        }
        NSDictionary *cue = item[@"cue"];
        const double cueStart = [cue[@"start"] doubleValue];
        if (cueStart > intervalStart + YTKACESkipSignatureAfterSponsor) break;
        if (YTKACESkipRegexMatches(pattern, item[@"text"])) return item;
    }
    return nil;
}

static NSDictionary *YTKACESkipFindContinuationAfterVoiceover(
    NSArray<NSDictionary *> *items, NSRegularExpression *pattern, double maxTime) {
    const NSUInteger count = items.count;
    for (NSUInteger i = 0; i < count; i++) {
        NSDictionary *item = items[i];
        if ([item[@"sponsor"] boolValue] ||
            !YTKACESkipIsTitleOnlySignature(item[@"text"])) {
            continue;
        }
        NSDictionary *itemCue = item[@"cue"];
        const double itemStart = [itemCue[@"start"] doubleValue];
        if (itemStart > maxTime) break;
        const double signatureLimit = itemStart + YTKACESkipOpeningSignatureWindow;
        NSDictionary *candidate = nil;
        double end = itemStart + YTKACESkipCueDuration(itemCue);
        for (NSUInteger j = i + 1; j < count; j++) {
            NSDictionary *next = items[j];
            NSDictionary *nextCue = next[@"cue"];
            const double nextStart = [nextCue[@"start"] doubleValue];
            if (nextStart > maxTime) break;
            if (nextStart - end > YTKACESkipOpeningContinuationGap) break;
            end = MAX(end, nextStart + YTKACESkipCueDuration(nextCue));
            if ([next[@"sponsor"] boolValue] ||
                YTKACESkipIsTitleOnlySignature(next[@"text"])) {
                continue;
            }
            if (candidate == nil) candidate = next;
            if (nextStart <= signatureLimit &&
                YTKACESkipRegexMatches(pattern, next[@"text"])) {
                return YTKACESkipSignatureResult(next, @"intro-continuation", NAN);
            }
        }
        if (candidate != nil) {
            return YTKACESkipSignatureResult(candidate, @"intro-continuation", NAN);
        }
    }
    return nil;
}

static NSDictionary *YTKACESkipFindOpeningTarget(NSArray<NSDictionary *> *items,
                                                 NSString *type,
                                                 double introSeconds,
                                                 double gapThreshold) {
    NSRegularExpression *pattern = YTKACESkipOpeningPattern(type);
    if (pattern == nil) return nil;
    const double maxTime = introSeconds + YTKACESkipOpeningSignatureWindow;
    NSArray<NSMutableDictionary *> *intervals = YTKACESkipSpeechIntervals(items);
    double previousEnd = 0.0;
    for (NSMutableDictionary *interval in intervals) {
        const double intervalStart = [interval[@"start"] doubleValue];
        if (intervalStart > maxTime) break;
        const double gap = intervalStart - previousEnd;
        if (gap >= gapThreshold) {
            NSDictionary *match = YTKACESkipFindSignatureInInterval(interval, pattern);
            if (match != nil) {
                NSMutableDictionary *result =
                    YTKACESkipSignatureResult(match, @"silence-gap", NAN);
                result[@"gapSeconds"] = @(YTKACESkipRoundTime(gap));
                return result;
            }
        }
        previousEnd = MAX(previousEnd, [interval[@"end"] doubleValue]);
    }
    NSDictionary *continuation =
        YTKACESkipFindContinuationAfterVoiceover(items, pattern, maxTime);
    if (continuation != nil) return continuation;

    const double minTime = MAX(2.0, introSeconds * 0.5);
    for (NSDictionary *item in items) {
        if ([item[@"sponsor"] boolValue] ||
            YTKACESkipIsTitleOnlySignature(item[@"text"])) {
            continue;
        }
        NSDictionary *cue = item[@"cue"];
        const double cueStart = [cue[@"start"] doubleValue];
        if (cueStart < minTime) continue;
        if (cueStart > maxTime) break;
        if (YTKACESkipRegexMatches(pattern, item[@"text"])) {
            return YTKACESkipSignatureResult(item, @"content-signature", NAN);
        }
    }
    return nil;
}

static NSDictionary *YTKACESkipFindContentSignatureTarget(NSArray<NSDictionary *> *items,
                                                          NSString *type,
                                                          double introSeconds) {
    for (NSDictionary *item in items) {
        if ([item[@"sponsor"] boolValue]) continue;
        if ([item[@"text"] containsString:@"itt vagyunk"]) {
            return YTKACESkipSignatureResult(item, @"content-signature", NAN);
        }
    }
    if ([type isEqualToString:YTKACESkipRicsCastType]) {
        NSRegularExpression *voiceover = YTKACESkipRegex(@"\\bez itt a ric", 0);
        for (NSDictionary *item in items) {
            if ([item[@"sponsor"] boolValue]) continue;
            if (YTKACESkipRegexMatches(voiceover, item[@"text"])) {
                NSDictionary *cue = item[@"cue"];
                const double cueStart = [cue[@"start"] doubleValue];
                return YTKACESkipSignatureResult(
                    item, @"intro-voiceover",
                    cueStart + (introSeconds - YTKACESkipRicsCastVoiceoverBaseline));
            }
        }
    }
    if ([type isEqualToString:@"otos"]) {
        NSRegularExpression *voiceover = YTKACESkipRegex(@"\\bez itt az adj\\b", 0);
        NSUInteger voiceIndex = NSNotFound;
        for (NSUInteger index = 0; index < items.count; index++) {
            NSDictionary *item = items[index];
            if ([item[@"sponsor"] boolValue]) continue;
            if (YTKACESkipRegexMatches(voiceover, item[@"text"])) {
                voiceIndex = index;
                break;
            }
        }
        if (voiceIndex != NSNotFound) {
            NSDictionary *first = items[voiceIndex];
            NSDictionary *firstCue = first[@"cue"];
            double end = [firstCue[@"start"] doubleValue] + YTKACESkipCueDuration(firstCue);
            for (NSUInteger index = voiceIndex + 1; index < items.count; index++) {
                NSDictionary *item = items[index];
                if ([item[@"sponsor"] boolValue]) break;
                NSDictionary *cue = item[@"cue"];
                const double cueStart = [cue[@"start"] doubleValue];
                if (cueStart - end > YTKACESkipSpeechMergeGap) break;
                if ([item[@"text"] containsString:@"itt vagyunk"]) break;
                end = MAX(end, cueStart + YTKACESkipCueDuration(cue));
            }
            return YTKACESkipSignatureResult(first, @"intro-voiceover", end);
        }
    }
    return nil;
}

NSDictionary *YTKACESkipFindRicsSkipTarget(NSArray<NSDictionary *> *cues,
                                           NSString *forcedType,
                                           double introSeconds) {
    if (![cues isKindOfClass:NSArray.class] || cues.count == 0) return nil;
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    for (NSUInteger index = 0; index < cues.count; index++) {
        NSDictionary *cue = cues[index];
        if (![cue isKindOfClass:NSDictionary.class]) continue;
        id startValue = cue[@"start"];
        if (![startValue isKindOfClass:NSNumber.class] || !isfinite([startValue doubleValue])) continue;
        if ([startValue doubleValue] > YTKACESkipRicsSearchSeconds) continue;
        NSString *text = YTKACESkipNormalizeText(cue[@"text"]);
        if (text.length == 0) continue;
        [items addObject:[@{
            @"cue": cue,
            @"text": text,
            @"sponsor": @(YTKACESkipIsSponsorCue(cue[@"text"])),
            @"order": @(index)
        } mutableCopy]];
    }
    if (items.count == 0) return nil;
    [items sortUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
        NSDictionary *leftCue = left[@"cue"];
        NSDictionary *rightCue = right[@"cue"];
        const double leftStart = [leftCue[@"start"] doubleValue];
        const double rightStart = [rightCue[@"start"] doubleValue];
        if (leftStart < rightStart) return NSOrderedAscending;
        if (leftStart > rightStart) return NSOrderedDescending;
        const NSInteger leftOrder = [left[@"order"] integerValue];
        const NSInteger rightOrder = [right[@"order"] integerValue];
        if (leftOrder < rightOrder) return NSOrderedAscending;
        if (leftOrder > rightOrder) return NSOrderedDescending;
        return NSOrderedSame;
    }];

    NSString *type = (forcedType.length != 0 && YTKACESkipTypeLabel(forcedType) != nil)
        ? forcedType : nil;
    if (type == nil) {
        NSMutableArray<NSDictionary *> *itemCues = [NSMutableArray array];
        for (NSDictionary *item in items) [itemCues addObject:item[@"cue"]];
        type = YTKACESkipInferTypeFromTranscript(itemCues);
    }
    if (type == nil) return nil;

    id introValue = (isfinite(introSeconds) && introSeconds > 0.0)
        ? @(introSeconds) : nil;
    const double normalizedIntro = YTKACESkipNormalizeIntroSeconds(introValue, type);

    NSDictionary *result = nil;
    if ([type isEqualToString:YTKACESkipRicsCastType] || [type isEqualToString:@"otos"]) {
        result = YTKACESkipFindContentSignatureTarget(items, type, normalizedIntro);
    } else {
        result = YTKACESkipFindOpeningTarget(items, type, normalizedIntro, 4.5);
    }
    if (result == nil) result = YTKACESkipBuildFallbackTarget(type, normalizedIntro);
    if (result == nil) return nil;
    NSMutableDictionary *final = [result mutableCopy];
    final[@"type"] = type;
    final[@"typeLabel"] = YTKACESkipTypeLabel(type) ?: @"Intro";
    final[@"introSeconds"] = @(normalizedIntro);
    final[@"target"] = @(YTKACESkipRoundTime([final[@"target"] doubleValue]));
    const double seekTime = final[@"seekTime"] == nil || final[@"seekTime"] == [NSNull null]
        ? [final[@"target"] doubleValue] : [final[@"seekTime"] doubleValue];
    final[@"seekTime"] = @(YTKACESkipRoundTime(seekTime));
    const double target = [final[@"target"] doubleValue];
    BOOL sponsorSkipped = NO;
    for (NSDictionary *item in items) {
        NSDictionary *cue = item[@"cue"];
        if ([item[@"sponsor"] boolValue] &&
            [cue[@"start"] doubleValue] < target - 0.5) {
            sponsorSkipped = YES;
            break;
        }
    }
    final[@"sponsorSkipped"] = @(sponsorSkipped);
    return final;
}

#pragma mark - Formatting

NSString *YTKACESkipFormatSeconds(double value) {
    if (!isfinite(value)) return @"0";
    const double rounded = round(value * 10.0) / 10.0;
    if (fabs(rounded - round(rounded)) < 0.0001) {
        return [NSString stringWithFormat:@"%.0f", rounded];
    }
    return [NSString stringWithFormat:@"%.1f", rounded];
}

NSString *YTKACESkipFormatClock(double value) {
    const long long total = (long long)MAX(0.0, round(isfinite(value) ? value : 0.0));
    return [NSString stringWithFormat:@"%lld:%02lld", total / 60, total % 60];
}
