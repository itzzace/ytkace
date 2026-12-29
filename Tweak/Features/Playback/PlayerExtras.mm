#import <UIKit/UIKit.h>
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"
#import "../../UI/OverlayButtonHost.h"
#import "../../UI/Notice.h"
#import "../../Runtime/Localization.h"
#import "AudioTrackChoice.h"

#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>
#import <objc/runtime.h>

// Smaller player, Shorts and comments options that each come down to one or
// two YouTube methods.

static BOOL YTKACEOn(NSString *key) {
    return YTKACEFeatureEnabled([@"YTKACE.Preference." stringByAppendingString:key]);
}

static id YTKACEGet(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return object != nil && [object respondsToSelector:selector]
        ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

#pragma mark - Fullscreen title

static IMP OriginalTitleViewHidden;

static BOOL YTKACETitleViewHidden(id receiver, SEL selector) {
    if (YTKACEOn(@"Player.FullscreenTitleHidden")) return YES;
    return ((BOOL (*)(id, SEL))OriginalTitleViewHidden)(receiver, selector);
}

#pragma mark - Time left

// 0: YouTube decides (tap to switch), 1: always time left, 2: never.
static NSInteger YTKACETimeLeftMode(void) {
    return [YTKACEPreferenceObject(@"YTKACE.Preference.Overlay.TimeLeft") integerValue];
}

static IMP OriginalSetShowsTimeLeft;

static void YTKACESetShowsTimeLeft(id receiver, SEL selector, BOOL show) {
    NSInteger mode = YTKACETimeLeftMode();
    if (mode == 1) show = YES;
    if (mode == 2) show = NO;
    ((void (*)(id, SEL, BOOL))OriginalSetShowsTimeLeft)(receiver, selector, show);
}

static IMP OriginalSetActiveSingleVideo;

static void YTKACESetActiveSingleVideo(id receiver, SEL selector, id video) {
    ((void (*)(id, SEL, id))OriginalSetActiveSingleVideo)(receiver, selector, video);
    if (YTKACETimeLeftMode() != 1) return;
    id bar = YTKACEGet(receiver, @"playerBar");
    SEL setter = NSSelectorFromString(@"setShouldDisplayTimeRemaining:");
    if ([bar respondsToSelector:setter]) ((void (*)(id, SEL, BOOL))objc_msgSend)(bar, setter, YES);
}

#pragma mark - Chapter snapping

static IMP OriginalScrubToChapter;

static void YTKACEScrubToChapter(id receiver, SEL selector, id bar, CGFloat time, BOOL snap) {
    if (YTKACEOn(@"Player.ChapterSnapDisabled")) snap = NO;
    ((void (*)(id, SEL, id, CGFloat, BOOL))OriginalScrubToChapter)(receiver, selector, bar, time, snap);
}

#pragma mark - Audio track

// Dubbed videos start in your language. Audio Track plays the video's own audio or a
// language of your choice instead, and Skip Auto-Dubs never lets YouTube's auto-dub play.
// The video is loaded with the right track, so nothing else is heard first. If the player
// still selects another one, it is switched. A track picked by hand stays until the video
// is closed.
static NSString *const YTKACEAudioTrackKey = @"YTKACE.Preference.Playback.AudioTrack";

static BOOL YTKACEAudioActive(void) {
    return YTKACEFeatureEnabled(YTKACEMasterEnabledKey) &&
        ([YTKACEPreferenceObject(YTKACEAudioTrackKey) integerValue] != YTKACEAudioChoice::Default ||
         YTKACEOn(@"Playback.AutoDubsSkipped"));
}

static BOOL YTKACEAudioFlag(id track, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [track respondsToSelector:selector] && ((BOOL (*)(id, SEL))objc_msgSend)(track, selector);
}

static NSString *YTKACEAudioIdentifier(id track) {
    NSString *identifier = YTKACEGet(track, @"id_p");
    return [identifier isKindOfClass:NSString.class] ? identifier : @"";
}

static NSInteger YTKACEAudioIndex(NSArray *tracks, NSString *identifier) {
    if (identifier.length == 0) return -1;
    for (NSUInteger i = 0; i < tracks.count; i++) {
        if ([YTKACEAudioIdentifier(tracks[i]) isEqualToString:identifier]) return (NSInteger)i;
    }
    return -1;
}

// The index of the track the settings ask for, or -1 to leave what plays.
static int YTKACEAudioTarget(NSArray *tracks, NSInteger playing, BOOL starting) {
    std::vector<YTKACEAudioChoice::Track> choices;
    for (id track in tracks) {
        choices.push_back({YTKACEAudioIdentifier(track).UTF8String ?: "", (bool)YTKACEAudioFlag(track, @"isAutoDubbed")});
    }
    NSString *language = YTKACEPreferenceObject(@"YTKACE.Preference.Playback.AudioLanguage");
    if (![language isKindOfClass:NSString.class] || language.length == 0) language = YTKACEYouTubeRequestLanguage();
    const auto mode = (YTKACEAudioChoice::Mode)[YTKACEPreferenceObject(YTKACEAudioTrackKey) integerValue];
    return (starting ? YTKACEAudioChoice::chooseStart : YTKACEAudioChoice::choose)(
        choices, (int)playing, mode, language.UTF8String ?: "", YTKACEOn(@"Playback.AutoDubsSkipped"));
}

// The last track picked by hand, and the video it was picked in. YouTube makes a new object
// each time a video is opened and keeps it when the player reloads, so opening the video
// again starts over.
static __weak id YTKACEAudioPickedVideo;
static NSString *YTKACEAudioPickedTrack;

// `media` is an MLVideo.
static NSString *YTKACEAudioMediaID(id media) {
    NSString *identifier = YTKACEGet(media, @"ID");
    return [identifier isKindOfClass:NSString.class] ? identifier : @"";
}

static NSString *YTKACEAudioVideoID(id video) {
    return YTKACEAudioMediaID(YTKACEGet(YTKACEGet(YTKACEGet(video, @"videoData"), @"playbackData"), @"video"));
}

#pragma mark Before the video loads

static NSArray *YTKACEAudioTracksOfFormats(NSArray *formats) {
    NSMutableArray *tracks = [NSMutableArray array];
    if (![formats isKindOfClass:NSArray.class]) return tracks;
    for (id format in formats) {
        id track = YTKACEGet(format, @"audioTrack");
        NSString *identifier = YTKACEAudioIdentifier(track);
        if (identifier.length != 0 && YTKACEAudioIndex(tracks, identifier) < 0) [tracks addObject:track];
    }
    return tracks;
}

static NSArray *YTKACEAudioTracksOfMedia(id media) {
    id data = YTKACEGet(YTKACEGet(media, @"streamingData"), @"streamingData");
    NSArray *tracks = YTKACEAudioTracksOfFormats(YTKACEGet(data, @"adaptiveFormatsArray"));
    if (tracks.count != 0) return tracks;
    // HLS Streams takes the formats out of the response, and keeps YouTube's own.
    data = YTKACEGet(YTKACEHLSOriginalResponse(YTKACEAudioMediaID(media)), @"streamingData");
    return YTKACEAudioTracksOfFormats(YTKACEGet(data, @"adaptiveFormatsArray"));
}

// The one YouTube would start, or -1.
static NSInteger YTKACEAudioDefaultIndex(NSArray *tracks) {
    for (NSUInteger i = 0; i < tracks.count; i++) {
        if (YTKACEAudioFlag(tracks[i], @"audioIsDefault")) return (NSInteger)i;
    }
    return -1;
}

static id YTKACEAudioStartTrack(id playerItem, id video) {
    if (!YTKACEAudioActive()) return nil;
    id media = YTKACEGet(playerItem, @"video");
    NSArray *tracks = YTKACEAudioTracksOfMedia(media);
    if (tracks.count < 2) return nil;
    NSInteger target = -1;
    if (video != nil && video == YTKACEAudioPickedVideo) {
        target = YTKACEAudioIndex(tracks, YTKACEAudioPickedTrack);
    } else {
        target = YTKACEAudioTarget(tracks, YTKACEAudioDefaultIndex(tracks), YES);
    }
    return target >= 0 ? tracks[(NSUInteger)target] : nil;
}

// Set while YouTube builds the constraint a video is loaded with.
static thread_local __unsafe_unretained id YTKACEAudioStarting;

static IMP OriginalAudioConstraintInit;
static IMP OriginalAudioInitialConstraints;
static IMP OriginalAudioQueueConstraints;

static id YTKACEAudioConstraintInit(id receiver, SEL selector, id track, id quality, NSInteger reason, BOOL DRC) {
    if (YTKACEAudioStarting != nil) track = YTKACEAudioStarting;
    return ((id (*)(id, SEL, id, id, NSInteger, BOOL))OriginalAudioConstraintInit)(
        receiver, selector, track, quality, reason, DRC);
}

// `video` is nil for one loaded ahead of time. `settings` say if Stable Volume (DRC) is on.
static void YTKACEAudioStart(id playerItem, id video, id settings, void (^original)(void)) {
    id track = YTKACEAudioStartTrack(playerItem, video);
    YTKACEAudioStarting = track;
    original();
    YTKACEAudioStarting = nil;
    if (track == nil) return;
    NSString *identifier = YTKACEAudioIdentifier(track);
    id constraint = YTKACEGet(playerItem, @"audioFormatConstraint");
    BOOL set = [YTKACEAudioIdentifier(YTKACEGet(constraint, @"audioTrack")) isEqualToString:identifier];
    // YouTube builds no constraint when it has nothing to ask for. This is the one it builds
    // itself for a track alone: no quality config and reason 1.
    Class type = NSClassFromString(@"MLAudioFormatConstraint");
    SEL init = NSSelectorFromString(@"initWithAudioTrack:audioQualityConfig:formatSelectionReason:DRCEnabled:");
    SEL setter = NSSelectorFromString(@"setAudioFormatConstraint:");
    if (!set && constraint == nil && [type instancesRespondToSelector:init] && [playerItem respondsToSelector:setter]) {
        id made = ((id (*)(id, SEL, id, id, NSInteger, BOOL))objc_msgSend)(
            [type alloc], init, track, nil, 1, YTKACEAudioFlag(settings, @"DRCEnabled"));
        ((void (*)(id, SEL, id))objc_msgSend)(playerItem, setter, made);
        set = YES;
    }
    YTKACEDebugLog(@"audio", @"start %@ with %@ set=%d constraint=%@ quality=%@",
                   YTKACEAudioMediaID(YTKACEGet(playerItem, @"video")), identifier, set,
                   constraint == nil ? @"ours" : @"YouTube's",
                   YTKACEGet(constraint, @"audioQualityConfig") == nil ? @"nil" : @"given");
}

static void YTKACEAudioInitialConstraints(id receiver, SEL selector) {
    YTKACEAudioStart(YTKACEGet(receiver, @"playerItem"), receiver, YTKACEGet(receiver, @"mediaStickySettings"), ^{
        ((void (*)(id, SEL))OriginalAudioInitialConstraints)(receiver, selector);
    });
}

// The next video in a queue, loaded ahead of time.
static void YTKACEAudioQueueConstraints(id receiver, SEL selector, id playerItem, id settings) {
    YTKACEAudioStart(playerItem, nil, settings, ^{
        ((void (*)(id, SEL, id, id))OriginalAudioQueueConstraints)(receiver, selector, playerItem, settings);
    });
}

// HLS: the playlist from HLS Streams marks no track as default, and YouTube then takes the last
// one. Give the player its track before it reads the playlist. It has to be the playlist's own
// object: YouTube compares them whole.
static IMP OriginalAudioPlaylistLoaded;

static void YTKACEAudioPlaylistLoaded(id receiver, SEL selector, id playlist) {
    NSArray *tracks = YTKACEAudioTracksOfFormats(YTKACEGet(playlist, @"audioStreams"));
    if (tracks.count >= 2) {
        id player = YTKACEGet(receiver, @"delegate");
        id media = YTKACEGet(player, @"video");
        id asked = YTKACEGet(receiver, @"defaultAudioTrack") ?:
            YTKACEGet(YTKACEGet(player, @"audioFormatConstraint"), @"audioTrack");
        NSInteger index = YTKACEAudioIndex(tracks, YTKACEAudioIdentifier(asked));
        if (index < 0) {
            NSInteger expected = YTKACEAudioDefaultIndex(tracks);
            if (expected < 0) {
                NSArray *known = YTKACEAudioTracksOfMedia(media);
                const NSInteger usual = YTKACEAudioDefaultIndex(known);
                if (usual >= 0) expected = YTKACEAudioIndex(tracks, YTKACEAudioIdentifier(known[(NSUInteger)usual]));
            }
            index = YTKACEAudioActive() ? YTKACEAudioTarget(tracks, expected, YES) : -1;
            if (index < 0) index = expected;
        }
        // The plain setter: the HLS one also reports a track change, and nothing plays yet.
        Class base = NSClassFromString(@"MLStreamSelector");
        SEL setter = NSSelectorFromString(@"setDefaultAudioTrack:");
        if (index >= 0 && [receiver isKindOfClass:base] && [base instancesRespondToSelector:setter]) {
            ((void (*)(id, SEL, id))class_getMethodImplementation(base, setter))(
                receiver, setter, tracks[(NSUInteger)index]);
        }
        YTKACEDebugLog(@"audio", @"hls %@ asked %@, starts with %@ of %lu", YTKACEAudioMediaID(media),
                       YTKACEAudioIdentifier(asked),
                       index >= 0 ? YTKACEAudioIdentifier(tracks[(NSUInteger)index]) : @"none",
                       (unsigned long)tracks.count);
    }
    ((void (*)(id, SEL, id))OriginalAudioPlaylistLoaded)(receiver, selector, playlist);
}

// YouTube makes the playlist iOS plays from that one. It takes the last track for the default there
// too, and makes the playlist again, which loads the video again, when that is not the track it
// wants. So remember the right one, and let iOS switch tracks in the playlist it already has.
static const void *YTKACEAudioPlaylistTrackKey = &YTKACEAudioPlaylistTrackKey;
static IMP OriginalAudioBuildPlaylist;
static IMP OriginalAudioPlaylistTrack;
static IMP OriginalAudioSetPlaylistTrack;
static IMP OriginalAudioNewAssetPlayer;
static IMP OriginalAudioSelectTitle;

static id YTKACEAudioBuildPlaylist(id receiver, SEL selector, id playlists, id tags, id initial, id track,
                                   BOOL independent, id start) {
    id playlist = ((id (*)(id, SEL, id, id, id, id, BOOL, id))OriginalAudioBuildPlaylist)(
        receiver, selector, playlists, tags, initial, track, independent, start);
    if (YTKACEPlaybackFixMode() == 2 && playlist != nil) {
        objc_setAssociatedObject(playlist, YTKACEAudioPlaylistTrackKey, track, OBJC_ASSOCIATION_RETAIN);
    }
    return playlist;
}

static id YTKACEAudioPlaylistTrack(id receiver, SEL selector) {
    return objc_getAssociatedObject(receiver, YTKACEAudioPlaylistTrackKey) ?:
        ((id (*)(id, SEL))OriginalAudioPlaylistTrack)(receiver, selector);
}

static void YTKACEAudioSetPlaylistTrack(id receiver, SEL selector, id track) {
    id playlist = YTKACEGet(receiver, @"servingMasterPlaylist");
    const BOOL ours = playlist != nil && objc_getAssociatedObject(playlist, YTKACEAudioPlaylistTrackKey) != nil;
    NSArray *tracks = ours ? YTKACEAudioTracksOfFormats(YTKACEGet(playlist, @"audioStreams")) : nil;
    const NSInteger index = YTKACEAudioIndex(tracks, YTKACEAudioIdentifier(track));
    if (index >= 0) {
        track = tracks[(NSUInteger)index];
        objc_setAssociatedObject(playlist, YTKACEAudioPlaylistTrackKey, track, OBJC_ASSOCIATION_RETAIN);
    }
    ((void (*)(id, SEL, id))OriginalAudioSetPlaylistTrack)(receiver, selector, track);
}

// YouTube also makes the playlist again if its formats are only in another order, as they often
// are. With another track nothing else changed, so keep the playlist.
static IMP OriginalAudioHLSConstraint;
static IMP OriginalAudioUpdatePlaylist;
static thread_local BOOL YTKACEAudioOnlyTrackChanged;

static void YTKACEAudioHLSConstraint(id receiver, SEL selector, id constraint) {
    YTKACEAudioOnlyTrackChanged = YES;
    ((void (*)(id, SEL, id))OriginalAudioHLSConstraint)(receiver, selector, constraint);
    YTKACEAudioOnlyTrackChanged = NO;
}

static BOOL YTKACEAudioUpdatePlaylist(id receiver, SEL selector) {
    id playlist = YTKACEAudioOnlyTrackChanged ? YTKACEGet(receiver, @"servingMasterPlaylist") : nil;
    id track = playlist != nil ? objc_getAssociatedObject(playlist, YTKACEAudioPlaylistTrackKey) : nil;
    if (track != nil && [track isEqual:YTKACEGet(receiver, @"defaultAudioTrack")]) return NO;
    return ((BOOL (*)(id, SEL))OriginalAudioUpdatePlaylist)(receiver, selector);
}

static NSString *YTKACEAudioOptionTitle(AVMediaSelectionOption *option) {
    return [AVMetadataItem metadataItemsFromArray:option.commonMetadata withKey:AVMetadataCommonKeyTitle
                                         keySpace:AVMetadataKeySpaceCommon].firstObject.stringValue;
}

// `assetPlayer` is an MLAVAssetPlayer. The option has the track's name, or at least its language.
static void YTKACEAudioSelectOption(id assetPlayer, id track) {
    static const void *wantedKey = &wantedKey;
    AVPlayerItem *item = YTKACEGet(assetPlayer, @"playerItem");
    NSString *identifier = YTKACEAudioIdentifier(track);
    NSString *name = YTKACEGet(track, @"displayName");
    if (![item isKindOfClass:AVPlayerItem.class] || identifier.length == 0) return;
    objc_setAssociatedObject(item, wantedKey, identifier, OBJC_ASSOCIATION_COPY);
    [item.asset loadMediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicAudible
        completionHandler:^(AVMediaSelectionGroup *group, __unused NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            // Another track was picked meanwhile.
            if (![objc_getAssociatedObject(item, wantedKey) isEqual:identifier] || group.options.count < 2) return;
            const std::string tag = YTKACEAudioChoice::languageTag(identifier.UTF8String ?: "");
            AVMediaSelectionOption *pick = nil;
            BOOL named = NO;
            for (AVMediaSelectionOption *option in group.options) {
                named = name.length != 0 && [YTKACEAudioOptionTitle(option) isEqualToString:name];
                if (named || (pick == nil &&
                    YTKACEAudioChoice::languageTag(option.extendedLanguageTag.UTF8String ?: "") == tag)) pick = option;
                if (named) break;
            }
            AVMediaSelectionOption *current = [item.currentMediaSelection selectedMediaOptionInMediaSelectionGroup:group];
            YTKACEDebugLog(@"audio", @"hls iOS plays %@, wanted %@, found %@ by %@ of %lu",
                           current.extendedLanguageTag, identifier, pick.extendedLanguageTag,
                           named ? @"name" : @"language", (unsigned long)group.options.count);
            if (pick != nil && ![pick isEqual:current]) [item selectMediaOption:pick inMediaSelectionGroup:group];
        });
    }];
}

// `player` is an MLAVPlayer.
static id YTKACEAudioPlayerTrack(id player) {
    return YTKACEPlaybackFixMode() == 2 ? YTKACEGet(YTKACEGet(player, @"streamSelector"), @"defaultAudioTrack") : nil;
}

// iOS goes by the languages of the phone even if a track is marked as default. Tell it the
// language before it loads the playlist, so it starts with the right one.
static void YTKACEAudioNewAssetPlayer(id receiver, SEL selector, id assetPlayer) {
    id track = YTKACEAudioPlayerTrack(receiver);
    if (YTKACEPlaybackFixMode() == 2) {
        YTKACEDebugLog(@"audio", @"hls loads %@ with %@", YTKACEAudioMediaID(YTKACEGet(receiver, @"video")),
                       YTKACEAudioIdentifier(track));
    }
    AVPlayer *player = YTKACEGet(assetPlayer, @"player");
    NSString *language = [YTKACEAudioIdentifier(track) componentsSeparatedByString:@"."].firstObject;
    if (language.length != 0 && [player isKindOfClass:AVPlayer.class]) {
        [player setMediaSelectionCriteria:[[AVPlayerMediaSelectionCriteria alloc]
            initWithPreferredLanguages:@[language] preferredMediaCharacteristics:nil]
                forMediaCharacteristic:AVMediaCharacteristicAudible];
    }
    ((void (*)(id, SEL, id))OriginalAudioNewAssetPlayer)(receiver, selector, assetPlayer);
    if (track != nil) YTKACEAudioSelectOption(assetPlayer, track);
}

// YouTube's own way to switch without loading again. It selects nothing if no title matches.
static void YTKACEAudioSelectTitle(id receiver, SEL selector, NSString *title) {
    id track = YTKACEAudioPlayerTrack(YTKACEGet(receiver, @"delegate"));
    if (track != nil) {
        YTKACEAudioSelectOption(receiver, track);
        return;
    }
    ((void (*)(id, SEL, id))OriginalAudioSelectTitle)(receiver, selector, title);
}

#pragma mark While the video plays

@interface YTKACEAudioState : NSObject {
@public
    YTKACEAudioChoice::Progress progress;
}
@property(nonatomic, strong) id playing; // YTIAudioTrack the player last selected
@property(nonatomic, assign) BOOL scheduled;
@end

@implementation YTKACEAudioState
@end

static const void *YTKACEAudioStateKey = &YTKACEAudioStateKey;
static BOOL YTKACEAudioSwitching;

static YTKACEAudioState *YTKACEAudioStateFor(id controller) {
    YTKACEAudioState *state = objc_getAssociatedObject(controller, YTKACEAudioStateKey);
    if (state == nil) {
        state = [YTKACEAudioState new];
        objc_setAssociatedObject(controller, YTKACEAudioStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return state;
}

static id YTKACEAudioIvar(id controller, NSString *name) {
    @try {
        return [controller valueForKey:name];
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static void YTKACEAudioCheckSoon(id controller, NSTimeInterval delay);

static void YTKACEAudioCheck(id controller) {
    if (!YTKACEAudioActive()) return;
    YTKACEAudioState *state = YTKACEAudioStateFor(controller);
    NSArray *tracks = YTKACEAudioIvar(controller, @"_availableAudioTracks");
    SEL switcher = NSSelectorFromString(@"switchToAudioTrack:source:");
    if (![tracks isKindOfClass:NSArray.class] || tracks.count < 2 || ![controller respondsToSelector:switcher]) return;
    id video = YTKACEAudioIvar(controller, @"_video");
    if (video != nil && video == YTKACEAudioPickedVideo) state->progress.pickedByHand = true;

    // The selection can come before this controller listens, so ask the video first.
    id track = YTKACEGet(YTKACEGet(video, @"selectedAudioFormat"), @"audioTrack") ?: state.playing;
    const NSInteger playing = YTKACEAudioIndex(tracks, YTKACEAudioIdentifier(track));
    const int target = YTKACEAudioTarget(tracks, playing, NO);
    NSString *wanted = target >= 0 ? YTKACEAudioIdentifier(tracks[(NSUInteger)target]) : @"";
    NSString *constrained = YTKACEAudioIdentifier(YTKACEGet(YTKACEGet(video, @"audioFormatConstraint"), @"audioTrack"));
    // A TV does not say what it is set to: ask it once.
    const BOOL accepted = ![video respondsToSelector:NSSelectorFromString(@"audioFormatConstraint")] ||
        [constrained isEqualToString:wanted];
    if (YTKACEAudioChoice::nextStep(state->progress, playing >= 0, target, accepted) != YTKACEAudioChoice::Request) return;

    YTKACEDebugLog(@"audio", @"switch %@ from %@ to %@, constraint %@, request %d", YTKACEAudioVideoID(video),
                   YTKACEAudioIdentifier(track), wanted, constrained, state->progress.requests);
    YTKACEAudioSwitching = YES;
    ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(controller, switcher, tracks[(NSUInteger)target], 0);
    YTKACEAudioSwitching = NO;
    YTKACEAudioCheckSoon(controller, 0.7);
}

// Never from inside the player's own callbacks.
static void YTKACEAudioCheckSoon(id controller, NSTimeInterval delay) {
    YTKACEAudioState *state = YTKACEAudioStateFor(controller);
    if (delay == 0.0) {
        if (state.scheduled) return;
        state.scheduled = YES;
    }
    __weak id weakController = controller;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (delay == 0.0) state.scheduled = NO;
        id strong = weakController;
        if (strong != nil && YTKACEAudioStateFor(strong) == state) YTKACEAudioCheck(strong);
    });
}

static void YTKACEAudioPicked(id video, id track) {
    if (video == nil) return;
    YTKACEAudioPickedVideo = video;
    YTKACEAudioPickedTrack = [YTKACEAudioIdentifier(track) copy];
    YTKACEDebugLog(@"audio", @"picked by hand: %@ in %@", YTKACEAudioPickedTrack, YTKACEAudioVideoID(video));
}

// The newer audio menu goes to the player directly. 1 is a pick by hand.
static IMP OriginalAudioPlayerSetTrack;

static void YTKACEAudioPlayerSetTrack(id receiver, SEL selector, id track, NSInteger source) {
    if (source == 1 && !YTKACEAudioSwitching) YTKACEAudioPicked(YTKACEGet(receiver, @"activeVideo"), track);
    ((void (*)(id, SEL, id, NSInteger))OriginalAudioPlayerSetTrack)(receiver, selector, track, source);
}

// The track controller, under its name now (0) and its older one (1).
static IMP OriginalAudioSetActiveVideo[2];
static IMP OriginalAudioSetFormats[2];
static IMP OriginalAudioFormatsChanged[2];
static IMP OriginalAudioFormatSelected[2];
static IMP OriginalAudioSwitchTrack[2];

template <int Kind>
static void YTKACEAudioSetActiveVideo(id receiver, SEL selector, id video) {
    // YouTube also calls this again for the same video, and then does nothing.
    id current = YTKACEAudioIvar(receiver, @"_video");
    if (video == nil || current != video) {
        objc_setAssociatedObject(receiver, YTKACEAudioStateKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    ((void (*)(id, SEL, id))OriginalAudioSetActiveVideo[Kind])(receiver, selector, video);
    if (video != nil) YTKACEAudioCheckSoon(receiver, 0.0);
}

template <int Kind>
static void YTKACEAudioSetFormats(id receiver, SEL selector, id formats) {
    ((void (*)(id, SEL, id))OriginalAudioSetFormats[Kind])(receiver, selector, formats);
    YTKACEAudioCheckSoon(receiver, 0.0);
}

template <int Kind>
static void YTKACEAudioFormatsChanged(id receiver, SEL selector, id video, id formats) {
    ((void (*)(id, SEL, id, id))OriginalAudioFormatsChanged[Kind])(receiver, selector, video, formats);
    YTKACEAudioCheckSoon(receiver, 0.0);
}

template <int Kind>
static void YTKACEAudioFormatSelected(id receiver, SEL selector, id video, id format) {
    ((void (*)(id, SEL, id, id))OriginalAudioFormatSelected[Kind])(receiver, selector, video, format);
    id current = YTKACEAudioIvar(receiver, @"_video");
    id track = YTKACEGet(format, @"audioTrack");
    if (track == nil || (current != nil && current != video)) return;
    YTKACEAudioStateFor(receiver).playing = track;
    YTKACEAudioCheckSoon(receiver, 0.0);
}

template <int Kind>
static void YTKACEAudioSwitchTrack(id receiver, SEL selector, id track, NSInteger source) {
    YTKACEDebugLog(@"audio", @"track switch source=%ld %@ on %@", (long)source,
                   YTKACEAudioSwitching ? @"(ours)" : @"(not ours)", NSStringFromClass([receiver class]));
    // 1 is a pick by hand. YouTube's own switches, such as 2 for videos made of several, are not.
    if (!YTKACEAudioSwitching && source == 1) {
        YTKACEAudioStateFor(receiver)->progress.pickedByHand = true;
        YTKACEAudioPicked(YTKACEAudioIvar(receiver, @"_video"), track);
    }
    ((void (*)(id, SEL, id, NSInteger))OriginalAudioSwitchTrack[Kind])(receiver, selector, track, source);
}

template <int Kind>
static void YTKACEInstallAudioController(NSString *name) {
    YTKACEInstallInstanceHook(name, @"setActiveVideo:", (IMP)YTKACEAudioSetActiveVideo<Kind>,
                              &OriginalAudioSetActiveVideo[Kind]);
    YTKACEInstallInstanceHook(name, @"setUserSelectableFormats:", (IMP)YTKACEAudioSetFormats<Kind>,
                              &OriginalAudioSetFormats[Kind]);
    YTKACEInstallInstanceHook(name, @"singleVideo:selectableAudioFormatsDidChange:", (IMP)YTKACEAudioFormatsChanged<Kind>,
                              &OriginalAudioFormatsChanged[Kind]);
    YTKACEInstallInstanceHook(name, @"singleVideo:didSelectAudioFormat:", (IMP)YTKACEAudioFormatSelected<Kind>,
                              &OriginalAudioFormatSelected[Kind]);
    YTKACEInstallInstanceHook(name, @"switchToAudioTrack:source:", (IMP)YTKACEAudioSwitchTrack<Kind>,
                              &OriginalAudioSwitchTrack[Kind]);
}

static void YTKACEInstallAudioTrack(void) {
    YTKACEInstallInstanceHook(@"MLAudioFormatConstraint",
                              @"initWithAudioTrack:audioQualityConfig:formatSelectionReason:DRCEnabled:",
                              (IMP)YTKACEAudioConstraintInit, &OriginalAudioConstraintInit);
    YTKACEInstallInstanceHook(@"YTSingleVideoController", @"setInitialAudioAndVideoConstraints",
                              (IMP)YTKACEAudioInitialConstraints, &OriginalAudioInitialConstraints);
    YTKACEInstallClassHook(@"YTQueuePlayerUtil", @"setInitialFormatConstraintsOnPlayerItem:withMediaStickySettings:",
                           (IMP)YTKACEAudioQueueConstraints, &OriginalAudioQueueConstraints);
    YTKACEInstallInstanceHook(@"MLHLSStreamSelector", @"didLoadHLSMasterPlaylist:",
                              (IMP)YTKACEAudioPlaylistLoaded, &OriginalAudioPlaylistLoaded);
    YTKACEInstallClassHook(@"MLHLSMasterPlaylist",
                           @"buildMasterPlaylistWithPlaylists:mediaTags:initialPlaylist:defaultAudioTrack:"
                            "hasIndependentSegments:startTag:",
                           (IMP)YTKACEAudioBuildPlaylist, &OriginalAudioBuildPlaylist);
    YTKACEInstallInstanceHook(@"MLHLSMasterPlaylist", @"defaultAudioTrack",
                              (IMP)YTKACEAudioPlaylistTrack, &OriginalAudioPlaylistTrack);
    YTKACEInstallInstanceHook(@"MLHLSStreamSelector", @"setDefaultAudioTrack:",
                              (IMP)YTKACEAudioSetPlaylistTrack, &OriginalAudioSetPlaylistTrack);
    YTKACEInstallInstanceHook(@"MLHLSStreamSelector", @"updateServingMasterPlaylist",
                              (IMP)YTKACEAudioUpdatePlaylist, &OriginalAudioUpdatePlaylist);
    YTKACEInstallInstanceHook(@"MLAVPlayer", @"setAudioFormatConstraint:",
                              (IMP)YTKACEAudioHLSConstraint, &OriginalAudioHLSConstraint);
    YTKACEInstallInstanceHook(@"MLAVPlayer", @"setNewAssetPlayer:",
                              (IMP)YTKACEAudioNewAssetPlayer, &OriginalAudioNewAssetPlayer);
    YTKACEInstallInstanceHook(@"MLAVAssetPlayer", @"selectAudibleMediaWithTitle:",
                              (IMP)YTKACEAudioSelectTitle, &OriginalAudioSelectTitle);
    YTKACEInstallInstanceHook(@"YTPlayerViewController", @"setAudioTrack:source:",
                              (IMP)YTKACEAudioPlayerSetTrack, &OriginalAudioPlayerSetTrack);
    YTKACEInstallAudioController<0>(@"YTAudioTrackSwitchControllerImpl");
    YTKACEInstallAudioController<1>(@"YTAudioTrackSwitchController");
}

#pragma mark - Shorts

static IMP OriginalReelTopBarMove;
static IMP OriginalReelTopBarSetHidden;

// What YouTube last asked for, so turning Remove Top Bar off can show the bar again right away.
static const void *YTKACEReelTopBarWantsHiddenKey = &YTKACEReelTopBarWantsHiddenKey;
static NSHashTable<UIView *> *YTKACEReelTopBars;

static void YTKACEApplyReelTopBar(UIView *bar) {
    BOOL wanted = [objc_getAssociatedObject(bar, YTKACEReelTopBarWantsHiddenKey) boolValue];
    ((void (*)(id, SEL, BOOL))OriginalReelTopBarSetHidden)(bar, @selector(setHidden:),
                                                           wanted || YTKACEOn(@"Shorts.TopBarHidden"));
}

static void YTKACEReelTopBarMove(UIView *receiver, SEL selector) {
    ((void (*)(id, SEL))OriginalReelTopBarMove)(receiver, selector);
    if (receiver.window == nil) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        YTKACEReelTopBars = [NSHashTable weakObjectsHashTable];
        [NSNotificationCenter.defaultCenter addObserverForName:YTKACEPreferencesDidChangeNotification object:nil
                                                         queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            if (![note.userInfo[@"key"] isEqual:@"YTKACE.Preference.Shorts.TopBarHidden"]) return;
            for (UIView *bar in YTKACEReelTopBars.allObjects) YTKACEApplyReelTopBar(bar);
        }];
    });
    [YTKACEReelTopBars addObject:receiver];
    YTKACEApplyReelTopBar(receiver);
}

static void YTKACEReelTopBarSetHidden(id receiver, SEL selector, BOOL hidden) {
    objc_setAssociatedObject(receiver, YTKACEReelTopBarWantsHiddenKey, @(hidden), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ((void (*)(id, SEL, BOOL))OriginalReelTopBarSetHidden)(receiver, selector,
                                                           hidden || YTKACEOn(@"Shorts.TopBarHidden"));
}

// "Add a comment" box some Shorts show along the bottom.
static IMP OriginalSetBottomActionBar;

static void YTKACESetBottomActionBar(id receiver, SEL selector, id view) {
    if (YTKACEOn(@"Shorts.CommentBoxHidden")) return;
    ((void (*)(id, SEL, id))OriginalSetBottomActionBar)(receiver, selector, view);
}

#pragma mark - Comments header

static IMP OriginalPanelHeaderLayout;

static void YTKACEPanelHeaderLayout(UIView *receiver, SEL selector) {
    ((void (*)(id, SEL))OriginalPanelHeaderLayout)(receiver, selector);
    if (YTKACEOn(@"Comments.InfoHidden")) {
        UIView *info = YTKACEGet(receiver, @"informationButton");
        if ([info isKindOfClass:UIView.class]) info.hidden = YES;
    }
    if (YTKACEOn(@"Comments.SortHidden")) {
        UIView *sort = YTKACEGet(receiver, @"sortFilterMenuButton");
        if ([sort isKindOfClass:UIView.class]) sort.hidden = YES;
    }
    if (YTKACEOn(@"Comments.CommunityHidden")) {
        for (UIView *button in receiver.subviews) {
            if (![NSStringFromClass(button.class) isEqualToString:@"YTQTMButton"]) continue;
            id renderer = nil;
            @try {
                renderer = [button valueForKey:@"_buttonRenderer"];
            } @catch (__unused NSException *exception) {
                continue;
            }
            if ([[renderer description] containsString:@"FEcommunity_page"]) button.hidden = YES;
        }
    }
}

#pragma mark - Mute, Share and Copy Link buttons

void YTKACEShareLinkNatively(NSURL *URL, UIView *source);

static UIViewController *YTKACEControllerOf(UIView *view, NSString *className) {
    for (UIResponder *responder = view; responder != nil; responder = responder.nextResponder) {
        if ([NSStringFromClass(responder.class) isEqualToString:className]) return (UIViewController *)responder;
        if ([responder isKindOfClass:UIViewController.class]) {
            for (UIViewController *parent = (UIViewController *)responder; parent != nil; parent = parent.parentViewController) {
                if ([NSStringFromClass(parent.class) isEqualToString:className]) return parent;
            }
        }
    }
    return nil;
}

static id YTKACEPlayerFor(UIView *view) {
    return YTKACEControllerOf(view, @"YTPlayerViewController");
}

static const void *YTKACEMutedKey = &YTKACEMutedKey;

// Muted by our button: kept on the player, as YouTube has no getter for it.
static BOOL YTKACEPlayerMuted(id player) {
    return player != nil && [objc_getAssociatedObject(player, YTKACEMutedKey) boolValue];
}

static void YTKACESetMuteIcon(UIButton *button, BOOL muted) {
    UIImage *image = [UIImage systemImageNamed:muted ? @"speaker.slash.fill" : @"speaker.wave.2.fill"];
    [button setImage:image forState:UIControlStateNormal];
}

@interface YTKACEPlayerExtraTarget : NSObject
+ (instancetype)shared;
@end

@implementation YTKACEPlayerExtraTarget

+ (instancetype)shared {
    static YTKACEPlayerExtraTarget *target;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ target = [YTKACEPlayerExtraTarget new]; });
    return target;
}

- (void)mute:(UIButton *)button {
    id player = YTKACEPlayerFor(button);
    SEL setter = NSSelectorFromString(@"setMuted:");
    if (![player respondsToSelector:setter]) return;
    BOOL muted = !YTKACEPlayerMuted(player);
    ((void (*)(id, SEL, BOOL))objc_msgSend)(player, setter, muted);
    id video = YTKACEGet(player, @"activeVideo");
    if ([video respondsToSelector:setter]) ((void (*)(id, SEL, BOOL))objc_msgSend)(video, setter, muted);
    objc_setAssociatedObject(player, YTKACEMutedKey, @(muted), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    YTKACESetMuteIcon(button, muted);
    SEL getter = NSSelectorFromString(@"isMuted");
    YTKACEDebugLog(@"mute", @"set %d video=%@ reads=%d", muted, NSStringFromClass([video class]),
                   [video respondsToSelector:getter] ? ((BOOL (*)(id, SEL))objc_msgSend)(video, getter) : -1);
}

- (void)share:(UIButton *)button {
    // The iOS share sheet: the player's own share only offers Copy Link.
    NSString *videoID = YTKACEGet(YTKACEPlayerFor(button), @"currentVideoID");
    YTKACEDebugLog(@"share", @"button video=%@", videoID);
    if (![videoID isKindOfClass:NSString.class] || videoID.length == 0) return;
    YTKACEShareLinkNatively([NSURL URLWithString:[@"https://youtu.be/" stringByAppendingString:videoID]], button);
}

- (void)copyLink:(UIButton *)button {
    id player = YTKACEPlayerFor(button);
    NSString *videoID = YTKACEGet(player, @"currentVideoID");
    if (![videoID isKindOfClass:NSString.class] || videoID.length == 0) return;
    double time = 0.0;
    SEL timeSelector = NSSelectorFromString(@"currentVideoMediaTime");
    if ([player respondsToSelector:timeSelector]) time = ((double (*)(id, SEL))objc_msgSend)(player, timeSelector);
    NSString *link = time >= 1.0
        ? [NSString stringWithFormat:@"https://youtu.be/%@?t=%ld", videoID, (long)time]
        : [NSString stringWithFormat:@"https://youtu.be/%@", videoID];
    UIPasteboard.generalPasteboard.string = link;
    YTKACEShowNotice(YTKACELocalized(@"Link copied"));
}

@end

static void YTKACERegisterExtraButtons(void) {
    YTKACERegisterOverlayConfigurator(@"mute", ^(UIView *overlay, UIStackView *stack) {
        UIButton *button = YTKACEOverlayButton(stack, @"YTKACE Mute", @"speaker.wave.2.fill",
                                               YTKACEPlayerExtraTarget.shared, @selector(mute:));
        button.hidden = !YTKACEOn(@"Player.MuteButton");
        if (!button.hidden) YTKACESetMuteIcon(button, YTKACEPlayerMuted(YTKACEPlayerFor(overlay)));
    });
    YTKACERegisterOverlayConfigurator(@"share", ^(__unused UIView *overlay, UIStackView *stack) {
        UIButton *button = YTKACEOverlayButton(stack, @"YTKACE Share", @"square.and.arrow.up",
                                               YTKACEPlayerExtraTarget.shared, @selector(share:));
        button.hidden = !YTKACEOn(@"Player.ShareButton");
    });
    YTKACERegisterOverlayConfigurator(@"copylink", ^(__unused UIView *overlay, UIStackView *stack) {
        UIButton *button = YTKACEOverlayButton(stack, @"YTKACE Copy Link", @"link",
                                               YTKACEPlayerExtraTarget.shared, @selector(copyLink:));
        button.hidden = !YTKACEOn(@"Player.CopyLinkButton");
    });
}

#pragma mark - Hints and top bar

// Disable Hints: YouTube's own "hints disabled" setting, kept on.
static IMP YTKACEHintOriginals[6];

#define YTKACE_HINT_GETTER(index) \
    static BOOL YTKACEHintsDisabled##index(id receiver, SEL selector) { \
        if (YTKACEOn(@"General.HintsDisabled")) return YES; \
        return ((BOOL (*)(id, SEL))YTKACEHintOriginals[index])(receiver, selector); \
    }
#define YTKACE_HINT_SETTER(index) \
    static void YTKACESetHintsDisabled##index(id receiver, SEL selector, BOOL value) { \
        ((void (*)(id, SEL, BOOL))YTKACEHintOriginals[index])(receiver, selector, \
            value || YTKACEOn(@"General.HintsDisabled")); \
    }
YTKACE_HINT_GETTER(0)
YTKACE_HINT_GETTER(1)
YTKACE_HINT_GETTER(2)
YTKACE_HINT_SETTER(3)
YTKACE_HINT_SETTER(4)
YTKACE_HINT_SETTER(5)

#pragma mark - Install

void YTKACEInstallPlayerExtrasHooks(void) {
    YTKACERegisterExtraButtons();
    NSArray<NSString *> *settingsClasses = @[@"YTSettings", @"YTSettingsImpl", @"YTUserDefaults"];
    IMP getters[3] = {(IMP)YTKACEHintsDisabled0, (IMP)YTKACEHintsDisabled1, (IMP)YTKACEHintsDisabled2};
    IMP setters[3] = {(IMP)YTKACESetHintsDisabled3, (IMP)YTKACESetHintsDisabled4, (IMP)YTKACESetHintsDisabled5};
    for (NSUInteger index = 0; index < 3; index++) {
        YTKACEInstallInstanceHook(settingsClasses[index], @"areHintsDisabled", getters[index], &YTKACEHintOriginals[index]);
        YTKACEInstallInstanceHook(settingsClasses[index], @"setHintsDisabled:", setters[index], &YTKACEHintOriginals[index + 3]);
    }
    YTKACEInstallInstanceHook(@"YTMainAppControlsOverlayView", @"titleViewHidden",
                              (IMP)YTKACETitleViewHidden, &OriginalTitleViewHidden);
    YTKACEInstallInstanceHook(@"YTInlinePlayerBarContainerView", @"setShouldDisplayTimeRemaining:",
                              (IMP)YTKACESetShowsTimeLeft, &OriginalSetShowsTimeLeft);
    YTKACEInstallInstanceHook(@"YTPlayerBarController", @"setActiveSingleVideo:",
                              (IMP)YTKACESetActiveSingleVideo, &OriginalSetActiveSingleVideo);
    YTKACEInstallInstanceHook(@"YTInlinePlayerBarContainerView",
                              @"inlinePlayerBarView:didScrubToChapteredTime:shouldSnap:",
                              (IMP)YTKACEScrubToChapter, &OriginalScrubToChapter);
    YTKACEInstallAudioTrack();
    YTKACEInstallInstanceHook(@"YTReelTopBarView", @"didMoveToWindow",
                              (IMP)YTKACEReelTopBarMove, &OriginalReelTopBarMove);
    YTKACEInstallInstanceHook(@"YTReelTopBarView", @"setHidden:",
                              (IMP)YTKACEReelTopBarSetHidden, &OriginalReelTopBarSetHidden);
    YTKACEInstallInstanceHook(@"YTReelWatchRootView", @"setBottomActionBarView:",
                              (IMP)YTKACESetBottomActionBar, &OriginalSetBottomActionBar);
    YTKACEInstallInstanceHook(@"YTEngagementPanelHeaderView", @"layoutSubviews",
                              (IMP)YTKACEPanelHeaderLayout, &OriginalPanelHeaderLayout);
}
