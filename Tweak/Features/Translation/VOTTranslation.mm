// Voice-over translation: plays Yandex's translated narration over a YouTube
// video, in sync with the player, and lowers the original sound. A port of the
// idea behind the Voice Over Translation extension / its ReVanced patch.
//
// How it works:
//   1. A video starts -> its id goes to Yandex (VOTClient).
//   2. Yandex answers with a link to the narration, immediately or after a
//      wait (new videos can take minutes). We ask again until it is ready.
//   3. The narration plays in its own AVPlayer. A short timer keeps it on the
//      video's position and rate, and pauses it with the video.
//   4. While it plays, YouTube's own sound is lowered to the chosen level.
#import "VOTClient.h"
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../../Runtime/Localization.h"
#import "../../UI/Notice.h"
#import "../../UI/OverlayButtonHost.h"
#import "../Downloads/DownloadLog.h"
#import "../Playback/YouTubeVolume.h"

#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

static NSString *const YTKACEVOTButtonKey = @"YTKACE.Preference.VOT.Button";
static NSString *const YTKACEVOTAutoKey = @"YTKACE.Preference.VOT.Auto";
static NSString *const YTKACEVOTLanguageKey = @"YTKACE.Preference.VOT.Language";
static NSString *const YTKACEVOTOriginalVolumeKey = @"YTKACE.Preference.VOT.OriginalVolume";
static NSString *const YTKACEVOTTranslationVolumeKey = @"YTKACE.Preference.VOT.TranslationVolume";

static const NSTimeInterval YTKACEVOTGiveUpAfter = 20.0 * 60.0;
static const double YTKACEVOTMaxDrift = 0.45;
static const void *YTKACEVOTHoldAssociation = &YTKACEVOTHoldAssociation;

typedef NS_ENUM(NSInteger, YTKACEVOTState) {
    YTKACEVOTStateOff,        // not translating this video
    YTKACEVOTStateWorking,    // asking Yandex / waiting for the narration
    YTKACEVOTStateLoading,    // narration link received, audio loading
    YTKACEVOTStatePlaying,    // narration ready and following the video
    YTKACEVOTStateFailed,
};

double YTKACECurrentPlaybackRate(void);

#pragma mark - Preferences

static NSString *YTKACEVOTTargetLanguage(void) {
    NSString *value = [NSUserDefaults.standardUserDefaults stringForKey:YTKACEVOTLanguageKey];
    return value.length != 0 ? value : @"ru";
}

static double YTKACEVOTLevel(NSString *key, double fallback) {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:key];
    if (![value respondsToSelector:@selector(doubleValue)]) return fallback;
    return MIN(1.0, MAX(0.0, [value doubleValue] / 100.0));
}

static double YTKACEVOTObjectDouble(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (object == nil || ![object respondsToSelector:selector]) return 0.0;
    double value = ((double (*)(id, SEL))objc_msgSend)(object, selector);
    return isfinite(value) ? value : 0.0;
}

#pragma mark - Coordinator

@interface YTKACEVOTCoordinator : NSObject
+ (instancetype)sharedCoordinator;
@property(nonatomic, weak) UIButton *button;
- (void)videoActivated:(id)controller videoID:(NSString *)videoID;
- (void)buttonTapped;
- (void)buttonHeld:(UILongPressGestureRecognizer *)recognizer;
- (void)refreshButton;
@end

@implementation YTKACEVOTCoordinator {
    __weak id _controller;
    NSString *_videoID;
    YTKACEVOTState _state;
    BOOL _enabledForVideo;
    NSUInteger _generation;
    NSDate *_startedAt;
    NSInteger _failureCount;
    BOOL _failedAudioSent;
    NSString *_sourceLanguage;
    NSURL *_audioURL;
    AVPlayer *_audioPlayer;
    NSTimer *_timer;
    BOOL _seeking;
    BOOL _ducked;
    double _savedYouTubeVolume;
    BOOL _announcedWaiting;
    BOOL _announcedPlaying;
}

+ (instancetype)sharedCoordinator {
    static YTKACEVOTCoordinator *coordinator;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ coordinator = [YTKACEVOTCoordinator new]; });
    return coordinator;
}

- (BOOL)featureOn {
    return YTKACEFeatureEnabled(YTKACEVOTButtonKey);
}

#pragma mark Lifecycle

- (void)videoActivated:(id)controller videoID:(NSString *)videoID {
    if (![self featureOn] || videoID.length == 0) {
        if (_state != YTKACEVOTStateOff) [self stop];
        return;
    }
    // an ad is not the video: leave the narration as it is
    if ([self controllerShowsAd:controller]) return;
    // activation can repeat for the same video (quality changes)
    if (controller == _controller && [videoID isEqualToString:_videoID] && _state != YTKACEVOTStateOff) return;
    [self stop];
    _controller = controller;
    _videoID = [videoID copy];
    _enabledForVideo = YTKACEFeatureEnabled(YTKACEVOTAutoKey);
    if (YTKACEPlayerIsShorts(controller) || YTKACEQueueVideoIsLive(videoID, controller)) {
        _enabledForVideo = NO;
    }
    [self refreshButton];
    if (_enabledForVideo) [self start];
}

- (void)start {
    if (_videoID.length == 0 || _controller == nil) return;
    if (YTKACEPlayerIsShorts(_controller) || YTKACEQueueVideoIsLive(_videoID, _controller)) {
        YTKACEShowNotice(YTKACELocalized(@"Translation works for regular videos only"));
        return;
    }
    _generation++;
    _enabledForVideo = YES;
    _state = YTKACEVOTStateWorking;
    _startedAt = NSDate.date;
    _failureCount = 0;
    _failedAudioSent = NO;
    _announcedWaiting = NO;
    _announcedPlaying = NO;
    _sourceLanguage = @"en";
    [self refreshButton];
    [self requestFirst:YES generation:_generation];
}

// Ends everything for the current video and gives the original its volume back.
- (void)stop {
    _generation++;
    [_timer invalidate];
    _timer = nil;
    [_audioPlayer pause];
    [_audioPlayer replaceCurrentItemWithPlayerItem:nil];
    _audioPlayer = nil;
    _audioURL = nil;
    _seeking = NO;
    [self restoreVolume];
    _state = YTKACEVOTStateOff;
    [self refreshButton];
}

- (void)fail:(NSString *)reason {
    YTKACEDebugLog(@"vot", @"failed: %@", reason);
    [self stop];
    _state = YTKACEVOTStateFailed;
    [self refreshButton];
    YTKACEShowNotice(reason.length != 0 ? reason : YTKACELocalized(@"Translation failed"));
}

#pragma mark Yandex requests

- (void)requestFirst:(BOOL)first generation:(NSUInteger)generation {
    NSString *videoID = _videoID;
    double duration = YTKACEVOTObjectDouble(_controller, @"currentVideoTotalMediaTime");
    __weak YTKACEVOTCoordinator *weakSelf = self;
    [YTKACEVOTClient.sharedClient translateVideoID:videoID
                                          duration:duration
                                    sourceLanguage:_sourceLanguage
                                    targetLanguage:YTKACEVOTTargetLanguage()
                                      firstRequest:first
                                        completion:^(YTKACEVOTResult *result, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACEVOTCoordinator *strongSelf = weakSelf;
            if (strongSelf == nil || generation != strongSelf->_generation) return;
            [strongSelf handleResult:result error:error generation:generation];
        });
    }];
}

- (void)requestAgainAfter:(NSTimeInterval)delay generation:(NSUInteger)generation {
    __weak YTKACEVOTCoordinator *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        YTKACEVOTCoordinator *strongSelf = weakSelf;
        if (strongSelf == nil || generation != strongSelf->_generation) return;
        [strongSelf requestFirst:NO generation:generation];
    });
}

- (void)handleResult:(YTKACEVOTResult *)result error:(NSError *)error generation:(NSUInteger)generation {
    if (error != nil || result == nil) {
        _failureCount++;
        if (_failureCount > 3) {
            [self fail:error.localizedDescription ?: YTKACELocalized(@"Translation failed")];
            return;
        }
        [self requestAgainAfter:3.0 * _failureCount generation:generation];
        return;
    }
    _failureCount = 0;
    if (result.detectedLanguage.length != 0) _sourceLanguage = result.detectedLanguage;

    if ([NSDate.date timeIntervalSinceDate:_startedAt] > YTKACEVOTGiveUpAfter) {
        [self fail:YTKACELocalized(@"Translation took too long")];
        return;
    }

    switch (result.status) {
        case YTKACEVOTStatusFinished:
        case YTKACEVOTStatusPartContent:
            if (result.audioURL.length == 0) {
                [self fail:YTKACELocalized(@"Translation failed")];
                return;
            }
            [self attachAudioURL:[NSURL URLWithString:result.audioURL]];
            if (result.status == YTKACEVOTStatusPartContent) {
                // only the first part is ready: ask again for the whole narration
                NSTimeInterval wait = result.remainingSeconds > 0 ? result.remainingSeconds : 30.0;
                [self requestAgainAfter:MIN(MAX(wait, 5.0), 60.0) generation:generation];
            }
            return;
        case YTKACEVOTStatusWaiting:
        case YTKACEVOTStatusLongWaiting: {
            [self announceWaiting:result.remainingSeconds];
            NSTimeInterval wait = result.remainingSeconds > 0 ? result.remainingSeconds / 2.0 : 10.0;
            [self requestAgainAfter:MIN(MAX(wait, 5.0), 30.0) generation:generation];
            return;
        }
        case YTKACEVOTStatusAudioRequested: {
            [self announceWaiting:result.remainingSeconds];
            if (_failedAudioSent || result.translationID.length == 0) {
                [self requestAgainAfter:20.0 generation:generation];
                return;
            }
            _failedAudioSent = YES;
            __weak YTKACEVOTCoordinator *weakSelf = self;
            [YTKACEVOTClient.sharedClient sendFailedAudioForVideoID:_videoID
                                                      translationID:result.translationID
                                                         completion:^(NSError *sendError) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    YTKACEVOTCoordinator *strongSelf = weakSelf;
                    if (strongSelf == nil || generation != strongSelf->_generation) return;
                    if (sendError != nil) YTKACEDebugLog(@"vot", @"failed-audio send: %@", sendError);
                    [strongSelf requestAgainAfter:3.0 generation:generation];
                });
            }];
            return;
        }
        case YTKACEVOTStatusSessionRequired:
            [self fail:YTKACELocalized(@"Yandex needs a sign-in for this video")];
            return;
        case YTKACEVOTStatusFailed:
        default:
            [self fail:result.message.length != 0 ? result.message : YTKACELocalized(@"Yandex could not translate this video")];
            return;
    }
}

- (void)announceWaiting:(NSInteger)remaining {
    if (_announcedWaiting) return;
    _announcedWaiting = YES;
    NSString *text = remaining > 60
        ? [NSString stringWithFormat:YTKACELocalized(@"Translating, about %ld min"), (long)((remaining + 59) / 60)]
        : YTKACELocalized(@"Translating, please wait");
    YTKACEShowNotice(text);
}

#pragma mark Narration playback

- (void)attachAudioURL:(NSURL *)url {
    if (url == nil || [url isEqual:_audioURL]) return;
    _audioURL = url;
    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:url];
    // keep the voice natural at the video's speed
    item.audioTimePitchAlgorithm = AVAudioTimePitchAlgorithmSpectral;
    if (_audioPlayer == nil) {
        _audioPlayer = [[AVPlayer alloc] init];
        // the narration must not be scaled by YouTube's own volume level
        YTKACEYouTubeVolumeIgnore(_audioPlayer);
        _audioPlayer.volume = (float)YTKACEVOTLevel(YTKACEVOTTranslationVolumeKey, 1.0);
        _audioPlayer.actionAtItemEnd = AVPlayerActionAtItemEndPause;
    }
    [_audioPlayer replaceCurrentItemWithPlayerItem:item];
    _seeking = NO;
    _state = YTKACEVOTStateLoading;
    [self refreshButton];
    if (_timer == nil) {
        _timer = [NSTimer timerWithTimeInterval:0.25 target:self selector:@selector(tick) userInfo:nil repeats:YES];
        _timer.tolerance = 0.05;
        [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
    }
}

- (BOOL)controllerIsPlaying:(id)controller {
    SEL stateSelector = NSSelectorFromString(@"playerState");
    if (![controller respondsToSelector:stateSelector]) return YES;
    // playerState 3 is playing, the way the rest of YTKACE reads it
    return ((long long (*)(id, SEL))objc_msgSend)(controller, stateSelector) == 3;
}

- (BOOL)controllerShowsAd:(id)controller {
    SEL selector = NSSelectorFromString(@"isPlayingAd");
    if (![controller respondsToSelector:selector]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(controller, selector);
}

// Runs four times a second while a narration exists.
- (void)tick {
    id controller = _controller;
    if (controller == nil || _audioPlayer == nil) {
        [self stop];
        return;
    }
    AVPlayerItem *item = _audioPlayer.currentItem;
    if (item.status == AVPlayerItemStatusFailed) {
        [self fail:YTKACELocalized(@"Could not load the translated audio")];
        return;
    }
    if (item.status != AVPlayerItemStatusReadyToPlay) return;

    if (_state != YTKACEVOTStatePlaying) {
        _state = YTKACEVOTStatePlaying;
        [self refreshButton];
        if (!_announcedPlaying) {
            _announcedPlaying = YES;
            YTKACEShowNotice(YTKACELocalized(@"Translation on"));
        }
    }
    [self duckOriginal];

    if (![self controllerIsPlaying:controller] || [self controllerShowsAd:controller]) {
        if (_audioPlayer.rate != 0.0f) [_audioPlayer pause];
        return;
    }
    if (_seeking) return;

    const double videoTime = YTKACEVOTObjectDouble(controller, @"currentVideoMediaTime");
    double rate = YTKACECurrentPlaybackRate();
    if (!(rate >= 0.25 && rate <= 5.0)) rate = 1.0;
    const double audioDuration = CMTimeGetSeconds(item.duration);
    if (isfinite(audioDuration) && audioDuration > 0.0 && videoTime >= audioDuration) {
        // a partial narration ran out: wait for the full one
        if (_audioPlayer.rate != 0.0f) [_audioPlayer pause];
        return;
    }

    const double audioTime = CMTimeGetSeconds(_audioPlayer.currentTime);
    const double drift = isfinite(audioTime) ? audioTime - videoTime : 99.0;
    if (fabs(drift) > YTKACEVOTMaxDrift) {
        _seeking = YES;
        __weak YTKACEVOTCoordinator *weakSelf = self;
        [_audioPlayer seekToTime:CMTimeMakeWithSeconds(MAX(videoTime, 0.0), 1000)
                 toleranceBefore:kCMTimeZero
                  toleranceAfter:kCMTimeZero
               completionHandler:^(__unused BOOL finished) {
            dispatch_async(dispatch_get_main_queue(), ^{
                YTKACEVOTCoordinator *strongSelf = weakSelf;
                if (strongSelf == nil) return;
                strongSelf->_seeking = NO;
                strongSelf->_audioPlayer.rate = (float)rate;
            });
        }];
        return;
    }
    if (_audioPlayer.rate == 0.0f || fabs(_audioPlayer.rate - rate) > 0.01) {
        _audioPlayer.rate = (float)rate;
    }
}

#pragma mark Original sound

- (void)duckOriginal {
    if (!_ducked) {
        _ducked = YES;
        _savedYouTubeVolume = YTKACEYouTubeVolume();
    }
    YTKACESetYouTubeVolume(YTKACEVOTLevel(YTKACEVOTOriginalVolumeKey, 0.15));
    _audioPlayer.volume = (float)YTKACEVOTLevel(YTKACEVOTTranslationVolumeKey, 1.0);
}

- (void)restoreVolume {
    if (!_ducked) return;
    _ducked = NO;
    YTKACESetYouTubeVolume(_savedYouTubeVolume > 0.0 ? _savedYouTubeVolume : 1.0);
}

#pragma mark Button

- (void)refreshButton {
    UIButton *button = self.button;
    if (button == nil) return;
    button.hidden = ![self featureOn];
    switch (_state) {
        case YTKACEVOTStatePlaying: button.tintColor = UIColor.systemGreenColor; break;
        case YTKACEVOTStateWorking:
        case YTKACEVOTStateLoading: button.tintColor = UIColor.systemOrangeColor; break;
        case YTKACEVOTStateFailed: button.tintColor = UIColor.systemRedColor; break;
        default: button.tintColor = UIColor.whiteColor; break;
    }
}

- (void)buttonTapped {
    if (_controller == nil || _videoID.length == 0) {
        YTKACEShowNotice(YTKACELocalized(@"Open a video first"));
        return;
    }
    if (_state == YTKACEVOTStateOff || _state == YTKACEVOTStateFailed) {
        [self start];
    } else {
        _enabledForVideo = NO;
        [self stop];
    }
}

- (void)buttonHeld:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) return;
    [[UIImpactFeedbackGenerator.alloc initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    [self presentSettingsFrom:self.button];
}

#pragma mark Settings sheets

- (void)presentSettingsFrom:(UIView *)source {
    __weak YTKACEVOTCoordinator *weakSelf = self;
    BOOL automatic = YTKACEFeatureEnabled(YTKACEVOTAutoKey);
    NSArray<NSDictionary *> *entries = @[
        @{@"title": YTKACELocalized(@"Translate Every Video"),
          @"check": @(automatic),
          @"handler": [^{
              YTKACESetPreference(YTKACEVOTAutoKey, !automatic);
          } copy]},
        @{@"title": YTKACELocalized(@"Language"),
          @"value": [self languageName:YTKACEVOTTargetLanguage()],
          @"handler": [^{ [weakSelf presentLanguageSheetFrom:source]; } copy]},
        @{@"title": YTKACELocalized(@"Original Volume"),
          @"value": [NSString stringWithFormat:@"%.0f%%", YTKACEVOTLevel(YTKACEVOTOriginalVolumeKey, 0.15) * 100.0],
          @"handler": [^{
              [weakSelf presentVolumeSheetFrom:source key:YTKACEVOTOriginalVolumeKey
                                         title:YTKACELocalized(@"Original Volume")
                                       options:@[@0, @10, @15, @25, @40, @60, @100]];
          } copy]},
        @{@"title": YTKACELocalized(@"Translation Volume"),
          @"value": [NSString stringWithFormat:@"%.0f%%", YTKACEVOTLevel(YTKACEVOTTranslationVolumeKey, 1.0) * 100.0],
          @"handler": [^{
              [weakSelf presentVolumeSheetFrom:source key:YTKACEVOTTranslationVolumeKey
                                         title:YTKACELocalized(@"Translation Volume")
                                       options:@[@40, @60, @80, @100]];
          } copy]},
    ];
    YTKACEPresentNativeSheet(YTKACELocalized(@"Voice-Over Translation"), nil, source, entries);
}

- (NSString *)languageName:(NSString *)code {
    if ([code isEqualToString:@"en"]) return @"English";
    if ([code isEqualToString:@"kk"]) return @"Қазақша";
    return @"Русский";
}

- (void)presentLanguageSheetFrom:(UIView *)source {
    __weak YTKACEVOTCoordinator *weakSelf = self;
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    for (NSString *code in @[@"ru", @"en", @"kk"]) {
        [entries addObject:@{
            @"title": [self languageName:code],
            @"check": @([YTKACEVOTTargetLanguage() isEqualToString:code]),
            @"handler": [^{
                YTKACESetPreferenceObject(YTKACEVOTLanguageKey, code);
                YTKACEVOTCoordinator *strongSelf = weakSelf;
                // a different language is a different narration
                if (strongSelf != nil && strongSelf->_state != YTKACEVOTStateOff) [strongSelf start];
            } copy],
        }];
    }
    YTKACEPresentNativeSheet(YTKACELocalized(@"Language"), nil, source, entries);
}

- (void)presentVolumeSheetFrom:(UIView *)source key:(NSString *)key title:(NSString *)title options:(NSArray<NSNumber *> *)options {
    double current = [[NSUserDefaults.standardUserDefaults objectForKey:key] doubleValue];
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    for (NSNumber *value in options) {
        [entries addObject:@{
            @"title": [NSString stringWithFormat:@"%@%%", value],
            @"check": @(fabs(current - value.doubleValue) < 0.5),
            @"handler": [^{ YTKACESetPreferenceObject(key, value); } copy],
        }];
    }
    YTKACEPresentNativeSheet(title, nil, source, entries);
}

@end

#pragma mark - Entry points

void YTKACEVOTVideoActivated(id controller, NSString *videoID) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [YTKACEVOTCoordinator.sharedCoordinator videoActivated:controller videoID:videoID];
    });
}

void YTKACEInstallVOTHooks(void) {
    YTKACERegisterOverlayConfigurator(@"vot", ^(__unused UIView *overlay, UIStackView *stack) {
        YTKACEVOTCoordinator *coordinator = YTKACEVOTCoordinator.sharedCoordinator;
        UIButton *button = YTKACEOverlayButton(stack, @"YTKACE VOT", @"globe",
                                               coordinator, @selector(buttonTapped));
        if (objc_getAssociatedObject(button, YTKACEVOTHoldAssociation) == nil) {
            objc_setAssociatedObject(button, YTKACEVOTHoldAssociation, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            UILongPressGestureRecognizer *hold =
                [[UILongPressGestureRecognizer alloc] initWithTarget:coordinator action:@selector(buttonHeld:)];
            hold.minimumPressDuration = 0.45;
            [button addGestureRecognizer:hold];
        }
        coordinator.button = button;
        [coordinator refreshButton];
    });
}
