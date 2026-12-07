#import "DownloadPlaylists.h"
#import "DownloadSponsor.h"
#import "DownloadLog.h"
#import "MediaArtwork.h"
#import "../../Runtime/Preferences.h"

#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>

static NSString *const YTKACEPlaylistFileName = @"Playlists.json";

NSURL *YTKACEDownloadsRootDirectory(void) {
    return [YTKACEApplicationSupportDirectory()
        URLByAppendingPathComponent:@"Downloads" isDirectory:YES];
}

void YTKACEPostDownloadLibraryChanged(void) {
    dispatch_block_t post = ^{
        [NSNotificationCenter.defaultCenter
            postNotificationName:@"YTKACEDownloadLibraryChanged" object:nil];
    };
    NSThread.isMainThread ? post() : dispatch_async(dispatch_get_main_queue(), post);
}

NSArray<NSURL *> *YTKACEDownloadedMediaFiles(NSArray<NSString *> *categories) {
    static NSSet<NSString *> *extensions;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        extensions = [NSSet setWithArray:@[
            @"mp4", @"m4v", @"mov", @"m4a", @"mp3", @"aac", @"webm"
        ]];
    });
    NSURL *root = YTKACEDownloadsRootDirectory();
    NSMutableArray<NSURL *> *files = [NSMutableArray array];
    for (NSString *category in categories) {
        NSURL *directory = [root URLByAppendingPathComponent:category isDirectory:YES];
        [NSFileManager.defaultManager createDirectoryAtURL:directory
                               withIntermediateDirectories:YES attributes:nil error:nil];
        NSArray<NSURL *> *contents = [NSFileManager.defaultManager
            contentsOfDirectoryAtURL:directory
          includingPropertiesForKeys:@[NSURLContentModificationDateKey, NSURLFileSizeKey,
                                       NSURLIsRegularFileKey]
                             options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
        for (NSURL *URL in contents) {
            NSNumber *regular = nil;
            [URL getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nil];
            if (regular.boolValue &&
                [extensions containsObject:URL.pathExtension.lowercaseString]) {
                [files addObject:URL];
            }
        }
    }
    return files;
}

void YTKACEDeleteDownloadedFile(NSURL *URL) {
    if (URL == nil) return;
    [NSFileManager.defaultManager removeItemAtURL:URL error:nil];
    NSURL *base = URL.URLByDeletingPathExtension;
    for (NSString *extension in @[@"jpg", @"png", @"ytkace.json", @"srt", @"vtt"]) {
        [NSFileManager.defaultManager removeItemAtURL:
            [base URLByAppendingPathExtension:extension] error:nil];
    }
    [YTKACEDownloadPlaylistStore.sharedStore fileMovedFrom:URL to:nil];
    YTKACEPostDownloadLibraryChanged();
}

@implementation YTKACEDownloadPlaylist

- (NSDictionary *)dictionaryValue {
    NSMutableDictionary *value = [@{
        @"id": self.identifier ?: @"",
        @"title": self.title ?: @"",
        @"downloaded": @(self.downloaded),
        @"created": @(self.created.timeIntervalSince1970),
        @"items": self.items ?: @[]
    } mutableCopy];
    if (self.youtubeID.length != 0) value[@"youtube"] = self.youtubeID;
    return value;
}

+ (instancetype)playlistWithDictionary:(NSDictionary *)value {
    if (![value isKindOfClass:NSDictionary.class]) return nil;
    NSString *identifier = value[@"id"];
    if (![identifier isKindOfClass:NSString.class] || identifier.length == 0) return nil;
    YTKACEDownloadPlaylist *playlist = [self new];
    playlist.identifier = identifier;
    playlist.title = [value[@"title"] isKindOfClass:NSString.class] ? value[@"title"] : @"";
    playlist.youtubeID = [value[@"youtube"] isKindOfClass:NSString.class] ? value[@"youtube"] : nil;
    playlist.downloaded = [value[@"downloaded"] boolValue];
    playlist.created = [NSDate dateWithTimeIntervalSince1970:[value[@"created"] doubleValue]];
    playlist.items = [NSMutableArray array];
    if ([value[@"items"] isKindOfClass:NSArray.class]) {
        for (id item in value[@"items"]) {
            if ([item isKindOfClass:NSString.class] && ![playlist.items containsObject:item]) {
                [playlist.items addObject:item];
            }
        }
    }
    return playlist;
}

@end

@interface YTKACEDownloadPlaylistStore ()
@property(nonatomic, strong) NSMutableArray<YTKACEDownloadPlaylist *> *storage;
@end

@implementation YTKACEDownloadPlaylistStore

+ (instancetype)sharedStore {
    static YTKACEDownloadPlaylistStore *store;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        store = [self new];
        [store load];
    });
    return store;
}

- (NSURL *)fileURL {
    return [YTKACEDownloadsRootDirectory() URLByAppendingPathComponent:YTKACEPlaylistFileName];
}

- (void)load {
    self.storage = [NSMutableArray array];
    NSData *data = [NSData dataWithContentsOfURL:self.fileURL];
    if (data.length == 0) return;
    id list = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![list isKindOfClass:NSArray.class]) return;
    for (id value in list) {
        YTKACEDownloadPlaylist *playlist = [YTKACEDownloadPlaylist playlistWithDictionary:value];
        if (playlist != nil) [self.storage addObject:playlist];
    }
}

- (void)save {
    NSMutableArray *list = [NSMutableArray array];
    for (YTKACEDownloadPlaylist *playlist in self.storage) {
        [list addObject:[playlist dictionaryValue]];
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:list
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:nil];
    [NSFileManager.defaultManager createDirectoryAtURL:YTKACEDownloadsRootDirectory()
                           withIntermediateDirectories:YES attributes:nil error:nil];
    [data writeToURL:self.fileURL atomically:YES];
    YTKACEPostDownloadLibraryChanged();
}

- (NSArray<YTKACEDownloadPlaylist *> *)playlists {
    return [self.storage copy];
}

- (YTKACEDownloadPlaylist *)playlistWithIdentifier:(NSString *)identifier {
    for (YTKACEDownloadPlaylist *playlist in self.storage) {
        if ([playlist.identifier isEqualToString:identifier]) return playlist;
    }
    return nil;
}

- (YTKACEDownloadPlaylist *)createPlaylistWithTitle:(NSString *)title {
    YTKACEDownloadPlaylist *playlist = [YTKACEDownloadPlaylist new];
    playlist.identifier = NSUUID.UUID.UUIDString;
    playlist.title = title;
    playlist.created = NSDate.date;
    playlist.items = [NSMutableArray array];
    [self.storage addObject:playlist];
    [self save];
    return playlist;
}

- (NSString *)keyForVideoID:(NSString *)videoID audioOnly:(BOOL)audioOnly {
    return audioOnly ? [videoID stringByAppendingString:@"#audio"] : videoID;
}

- (NSURL *)URLForKey:(NSString *)key library:(NSDictionary<NSString *, NSURL *> *)library {
    NSURL *URL = library[key];
    if (URL != nil || [key hasPrefix:@"file:"]) return URL;
    // Playlists saved before audio copies had their own key.
    if ([key hasSuffix:@"#audio"]) return library[[key substringToIndex:key.length - 6]];
    return library[[key stringByAppendingString:@"#audio"]];
}

- (void)recordDownloadOfPlaylist:(NSString *)groupID
                           title:(NSString *)title
                        videoIDs:(NSArray<NSString *> *)videoIDs
                       audioOnly:(BOOL)audioOnly {
    if (groupID.length == 0 || videoIDs.count == 0) return;
    // Audio-only and video downloads of one playlist are separate groups.
    if (audioOnly) groupID = [groupID stringByAppendingString:@"#audio"];
    YTKACEDownloadPlaylist *playlist = nil;
    for (YTKACEDownloadPlaylist *candidate in self.storage) {
        if (candidate.downloaded && [candidate.youtubeID isEqualToString:groupID]) {
            playlist = candidate;
            break;
        }
    }
    if (playlist == nil) {
        playlist = [YTKACEDownloadPlaylist new];
        playlist.identifier = NSUUID.UUID.UUIDString;
        playlist.youtubeID = groupID;
        playlist.downloaded = YES;
        playlist.items = [NSMutableArray array];
        [self.storage addObject:playlist];
    }
    playlist.title = title.length != 0 ? title : playlist.title;
    playlist.created = NSDate.date;
    for (NSString *videoID in videoIDs) {
        if (videoID.length == 0) continue;
        NSString *key = [self keyForVideoID:videoID audioOnly:audioOnly];
        if (![playlist.items containsObject:key]) [playlist.items addObject:key];
    }
    YTKACEDownloadLog(@"playlist", @"group %@ items=%lu", groupID,
        (unsigned long)playlist.items.count);
    [self save];
}

- (void)renamePlaylist:(YTKACEDownloadPlaylist *)playlist title:(NSString *)title {
    if (title.length == 0) return;
    playlist.title = title;
    [self save];
}

- (void)deletePlaylist:(YTKACEDownloadPlaylist *)playlist {
    [self.storage removeObject:playlist];
    [self save];
}

- (void)addKeys:(NSArray<NSString *> *)keys toPlaylist:(YTKACEDownloadPlaylist *)playlist {
    for (NSString *key in keys) {
        if (key.length != 0 && ![playlist.items containsObject:key]) {
            [playlist.items addObject:key];
        }
    }
    [self save];
}

- (void)removeKey:(NSString *)key fromPlaylist:(YTKACEDownloadPlaylist *)playlist {
    [playlist.items removeObject:key];
    [self save];
}

- (void)setItems:(NSArray<NSString *> *)items forPlaylist:(YTKACEDownloadPlaylist *)playlist {
    NSMutableArray<NSString *> *unique = [NSMutableArray array];
    for (NSString *key in items) {
        if (key.length != 0 && ![unique containsObject:key]) [unique addObject:key];
    }
    playlist.items = unique;
    [self save];
}

- (void)moveItemInPlaylist:(YTKACEDownloadPlaylist *)playlist
                 fromIndex:(NSUInteger)from
                   toIndex:(NSUInteger)to {
    if (from >= playlist.items.count || to >= playlist.items.count || from == to) return;
    NSString *key = playlist.items[from];
    [playlist.items removeObjectAtIndex:from];
    [playlist.items insertObject:key atIndex:to];
    [self save];
}

- (NSString *)relativePathForURL:(NSURL *)URL {
    NSString *root = YTKACEDownloadsRootDirectory().URLByResolvingSymlinksInPath.path;
    NSString *path = URL.URLByResolvingSymlinksInPath.path;
    if ([path hasPrefix:[root stringByAppendingString:@"/"]]) {
        return [path substringFromIndex:root.length + 1];
    }
    return URL.lastPathComponent;
}

- (NSString *)keyForURL:(NSURL *)URL {
    NSString *videoID = YTKACEStoredVideoID(URL);
    if (videoID.length != 0) {
        return [self keyForVideoID:videoID
                         audioOnly:[URL.path containsString:@"/Downloads/Audio/"]];
    }
    return [@"file:" stringByAppendingString:[self relativePathForURL:URL]];
}

- (void)fileMovedFrom:(NSURL *)source to:(NSURL *)destination {
    NSString *old = [@"file:" stringByAppendingString:[self relativePathForURL:source]];
    NSString *replacement = destination == nil ? nil : [self keyForURL:destination];
    BOOL changed = NO;
    for (YTKACEDownloadPlaylist *playlist in self.storage) {
        NSUInteger index = [playlist.items indexOfObject:old];
        if (index == NSNotFound) continue;
        if (replacement.length != 0 && ![playlist.items containsObject:replacement]) {
            playlist.items[index] = replacement;
        } else {
            [playlist.items removeObjectAtIndex:index];
        }
        changed = YES;
    }
    if (changed) [self save];
}

- (NSDictionary<NSString *, NSURL *> *)libraryFilesByKey {
    NSMutableDictionary<NSString *, NSURL *> *library = [NSMutableDictionary dictionary];
    for (NSURL *URL in YTKACEDownloadedMediaFiles(@[@"Video", @"Audio", @"Shorts"])) {
        NSString *key = [self keyForURL:URL];
        if (library[key] == nil) library[key] = URL;
    }
    return library;
}

- (NSArray<NSURL *> *)resolvedURLsForPlaylist:(YTKACEDownloadPlaylist *)playlist
                                      library:(NSDictionary<NSString *, NSURL *> *)library {
    NSMutableArray<NSURL *> *URLs = [NSMutableArray array];
    for (NSString *key in playlist.items) {
        NSURL *URL = [self URLForKey:key library:library];
        if (URL != nil && ![URLs containsObject:URL]) [URLs addObject:URL];
    }
    return URLs;
}

@end

NSString *YTKACEMediaDurationText(NSTimeInterval duration) {
    if (!isfinite(duration) || duration <= 0.0) return @"--:--";
    NSInteger seconds = (NSInteger)llround(duration);
    NSInteger hours = seconds / 3600;
    NSInteger minutes = (seconds % 3600) / 60;
    if (hours > 0) {
        return [NSString stringWithFormat:@"%ld:%02ld:%02ld",
            (long)hours, (long)minutes, (long)(seconds % 60)];
    }
    return [NSString stringWithFormat:@"%ld:%02ld", (long)minutes, (long)(seconds % 60)];
}

static NSCache<NSString *, NSDictionary *> *YTKACEMediaInfoCache(void) {
    static NSCache *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSCache new];
        cache.countLimit = 600;
    });
    return cache;
}

static NSString *YTKACEMediaInfoKey(NSURL *URL) {
    NSNumber *size = nil;
    [URL getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
    return [NSString stringWithFormat:@"%@#%lld", URL.path, size.longLongValue];
}

static UIImage *YTKACEMediaThumb(UIImage *image) {
    if (image == nil || image.size.width <= 0.0 || image.size.height <= 0.0) return nil;
    CGSize target = CGSizeMake(320.0, 180.0);
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 2.0;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:target format:format];
    return [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *context) {
        CGSize size = image.size;
        CGFloat scale = MAX(target.width / size.width, target.height / size.height);
        CGSize drawn = CGSizeMake(size.width * scale, size.height * scale);
        [image drawInRect:CGRectMake((target.width - drawn.width) * 0.5,
                                     (target.height - drawn.height) * 0.5,
                                     drawn.width, drawn.height)];
    }];
}

static NSString *YTKACEMediaResolution(CGSize size) {
    CGFloat height = MIN(fabs(size.width), fabs(size.height));
    if (height <= 0.0) return @"";
    NSArray<NSNumber *> *standards = @[@144, @240, @360, @480, @720, @1080, @1440, @2160];
    NSNumber *closest = standards.firstObject;
    CGFloat distance = CGFLOAT_MAX;
    for (NSNumber *standard in standards) {
        CGFloat candidate = fabs(height - standard.doubleValue);
        if (candidate < distance) {
            closest = standard;
            distance = candidate;
        }
    }
    return [NSString stringWithFormat:@"%@p", closest];
}

NSDictionary *YTKACECachedMediaInfo(NSURL *URL) {
    return URL == nil ? nil : [YTKACEMediaInfoCache() objectForKey:YTKACEMediaInfoKey(URL)];
}

void YTKACELoadMediaInfo(NSURL *URL, void (^completion)(NSDictionary *info)) {
    if (URL == nil) return;
    static NSMutableDictionary<NSString *, NSMutableArray *> *pending;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ pending = [NSMutableDictionary dictionary]; });
    NSString *key = YTKACEMediaInfoKey(URL);
    NSDictionary *cached = [YTKACEMediaInfoCache() objectForKey:key];
    if (cached != nil) {
        completion(cached);
        return;
    }
    NSMutableArray *waiting = pending[key];
    if (waiting != nil) {
        [waiting addObject:[completion copy]];
        return;
    }
    pending[key] = [NSMutableArray arrayWithObject:[completion copy]];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableDictionary *info = [NSMutableDictionary dictionary];
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:URL options:nil];
        NSTimeInterval duration = CMTimeGetSeconds(asset.duration);
        info[@"duration"] = @(isfinite(duration) && duration > 0.0 ? duration : 0.0);
        AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        info[@"audio"] = @(track == nil);
        info[@"resolution"] = track == nil ? @"" : YTKACEMediaResolution(
            CGSizeApplyAffineTransform(track.naturalSize, track.preferredTransform));
        UIImage *image = YTKACEMediaArtworkImage(URL);
        if (image == nil && track != nil) {
            AVAssetImageGenerator *generator =
                [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
            generator.appliesPreferredTrackTransform = YES;
            generator.maximumSize = CGSizeMake(640.0, 360.0);
            CGImageRef frame = [generator copyCGImageAtTime:
                CMTimeMakeWithSeconds(duration > 2.0 ? 1.0 : 0.0, 600) actualTime:NULL error:nil];
            if (frame != NULL) {
                image = [UIImage imageWithCGImage:frame];
                CGImageRelease(frame);
            }
        }
        UIImage *thumb = YTKACEMediaThumb(image);
        if (thumb != nil) info[@"thumb"] = thumb;
        NSString *channel = YTKACEStoredChannelName(URL);
        if (channel.length != 0) info[@"channel"] = channel;
        dispatch_async(dispatch_get_main_queue(), ^{
            [YTKACEMediaInfoCache() setObject:info forKey:key];
            NSArray *callbacks = pending[key];
            [pending removeObjectForKey:key];
            for (void (^callback)(NSDictionary *) in callbacks) callback(info);
        });
    });
}
