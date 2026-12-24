#import "SponsorClient.h"
#import "SponsorPreferences.h"
#import "../../Runtime/Preferences.h"
#import <math.h>
#import <CommonCrypto/CommonDigest.h>

@interface YTKACESponsorClient ()
@property(nonatomic, strong) NSCache<NSString *, NSArray *> *cache;
@property(nonatomic, strong) NSURLSession *session;
@end

// Private Lookups: the server gets only the first 4 hex digits of the
// video ID's SHA-256 and answers for every video with that prefix.
static NSString *const YTKACESponsorPrivateKey = @"YTKACE.Preference.SponsorBlock.PrivateLookups";

static NSString *YTKACESponsorHashPrefix(NSString *videoID) {
    NSData *bytes = [videoID dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(bytes.bytes, (CC_LONG)bytes.length, digest);
    return [NSString stringWithFormat:@"%02x%02x", digest[0], digest[1]];
}

@implementation YTKACESponsorClient

+ (instancetype)sharedClient {
    static YTKACESponsorClient *client;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        client = [YTKACESponsorClient new];
    });
    return client;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _cache = [NSCache new];
        _cache.countLimit = 128;

        NSURLSessionConfiguration *configuration =
            NSURLSessionConfiguration.ephemeralSessionConfiguration;
        configuration.timeoutIntervalForRequest = 10.0;
        configuration.timeoutIntervalForResource = 15.0;
        configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        _session = [NSURLSession sessionWithConfiguration:configuration];
    }
    return self;
}

- (void)segmentsForVideoID:(NSString *)videoID
                completion:(YTKACESponsorCompletion)completion {
    if (videoID.length == 0) {
        completion(@[]);
        return;
    }

    [self segmentsForVideoID:videoID categories:YTKACESponsorEnabledCategories()
                  completion:completion];
}

- (void)segmentsForVideoID:(NSString *)videoID
                categories:(NSArray<NSString *> *)categories
                completion:(YTKACESponsorCompletion)completion {
    if (videoID.length == 0 || categories.count == 0) {
        completion(@[]);
        return;
    }
    NSString *cacheKey = [NSString stringWithFormat:@"%@|%@", videoID,
                          [categories componentsJoinedByString:@","]];

    NSArray *cached = [self.cache objectForKey:cacheKey];
    if (cached != nil) {
        completion(cached);
        return;
    }

    const BOOL privately = YTKACEFeatureEnabled(YTKACESponsorPrivateKey);
    NSString *address = @"https://sponsor.ajay.app/api/skipSegments";
    if (privately) address = [address stringByAppendingFormat:@"/%@", YTKACESponsorHashPrefix(videoID)];
    NSURLComponents *components = [NSURLComponents componentsWithString:address];
    NSData *categoryData = [NSJSONSerialization dataWithJSONObject:categories
                                                            options:0 error:nil];
    NSString *categoryJSON = categoryData == nil ? @"[]" :
        [[NSString alloc] initWithData:categoryData encoding:NSUTF8StringEncoding];
    NSArray<NSURLQueryItem *> *query = @[
        [NSURLQueryItem queryItemWithName:@"categories" value:categoryJSON],
        // Mute segments and whole-video labels come back too, not only skips.
        [NSURLQueryItem queryItemWithName:@"actionTypes" value:@"[\"skip\",\"mute\",\"full\"]"]
    ];
    if (!privately) {
        query = [@[[NSURLQueryItem queryItemWithName:@"videoID" value:videoID]] arrayByAddingObjectsFromArray:query];
    }
    components.queryItems = query;
    NSURL *url = components.URL;
    if (url == nil) {
        completion(@[]);
        return;
    }

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"GET";
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];

    __weak YTKACESponsorClient *weakSelf = self;
    NSURLSessionDataTask *task =
        [self.session dataTaskWithRequest:request
                       completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSMutableArray<NSDictionary<NSString *, id> *> *segments =
            [NSMutableArray array];
        NSHTTPURLResponse *http =
            [response isKindOfClass:NSHTTPURLResponse.class]
                ? (NSHTTPURLResponse *)response
                : nil;

        if (error == nil && http.statusCode == 200 && data.length <= 1024 * 1024) {
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSArray *videoSegments = !privately && [json isKindOfClass:NSArray.class] ? json : nil;
            if (privately && [json isKindOfClass:NSArray.class]) {
                for (id entry in (NSArray *)json) {
                    if ([entry isKindOfClass:NSDictionary.class] &&
                        [entry[@"videoID"] isEqual:videoID] &&
                        [entry[@"segments"] isKindOfClass:NSArray.class]) {
                        videoSegments = entry[@"segments"];
                        break;
                    }
                }
            }
            if (videoSegments != nil) {
                for (id item in videoSegments) {
                    if (![item isKindOfClass:NSDictionary.class]) {
                        continue;
                    }
                    id category = item[@"category"];
                    id values = item[@"segment"];
                    id actionType = item[@"actionType"];
                    NSString *action = [actionType isKindOfClass:NSString.class] ? actionType : @"skip";
                    if (![category isKindOfClass:NSString.class] ||
                        ![categories containsObject:category] ||
                        ![@[@"skip", @"mute", @"full"] containsObject:action] ||
                        ![values isKindOfClass:NSArray.class] ||
                        [values count] != 2) {
                        continue;
                    }
                    id startValue = values[0];
                    id endValue = values[1];
                    if (![startValue isKindOfClass:NSNumber.class] ||
                        ![endValue isKindOfClass:NSNumber.class]) {
                        continue;
                    }
                    double start = [startValue doubleValue];
                    double end = [endValue doubleValue];
                    // A whole-video label has no span of its own.
                    BOOL full = [action isEqualToString:@"full"];
                    if (!isfinite(start) || !isfinite(end) || start < 0.0 || (!full && end <= start)) {
                        continue;
                    }
                    if (full) start = end = 0.0;
                    id uuid = item[@"UUID"];
                    [segments addObject:@{@"start": @(start), @"end": @(end),
                                          @"category": category, @"action": action,
                                          @"uuid": [uuid isKindOfClass:NSString.class] ? uuid : @""}];
                }
            }
        }

        NSArray *result = [segments sortedArrayUsingComparator:
            ^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
                return [left[@"start"] compare:right[@"start"]];
            }];
        if (result.count != 0) {
            [weakSelf.cache setObject:result forKey:cacheKey];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(result);
        });
    }];
    [task resume];
}

@end
