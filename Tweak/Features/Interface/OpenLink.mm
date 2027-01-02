// Long-press the search button to open a YouTube link: the copied one, or one
// pasted into a box when the clipboard has none. Videos, playlists and
// channels are sent as YouTube's own commands, so they don't depend on the
// app's URL handler; other links go to it directly.
#import "OpenLink.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"
#import "../../UI/Notice.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

static const void *YTKACEOpenLinkGestureKey = &YTKACEOpenLinkGestureKey;

static id YTKACEOpenLinkMessage(NSString *className) {
    Class cls = NSClassFromString(className);
    return [cls respondsToSelector:@selector(message)]
        ? ((id (*)(id, SEL))objc_msgSend)(cls, @selector(message)) : nil;
}

static BOOL YTKACEOpenLinkSet(id object, id value, NSString *key) {
    if (object == nil || value == nil) return NO;
    @try {
        [object setValue:value forKey:key];
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

static BOOL YTKACEOpenLinkIsYouTubeHost(NSString *host) {
    host = host.lowercaseString;
    return [host isEqualToString:@"youtu.be"] || [host isEqualToString:@"youtube.com"] ||
        [host hasSuffix:@".youtube.com"];
}

// "90", "1m30s", "1h2m3s" -> seconds.
static NSInteger YTKACEOpenLinkSeconds(NSString *value) {
    if (value.length == 0) return 0;
    NSScanner *scanner = [NSScanner scannerWithString:value.lowercaseString];
    NSInteger total = 0;
    while (!scanner.isAtEnd) {
        NSInteger number = 0;
        if (![scanner scanInteger:&number]) break;
        NSString *unit = nil;
        [scanner scanCharactersFromSet:[NSCharacterSet characterSetWithCharactersInString:@"hms"] intoString:&unit];
        if ([unit isEqualToString:@"h"]) total += number * 3600;
        else if ([unit isEqualToString:@"m"]) total += number * 60;
        else total += number;
    }
    return MAX(0, total);
}

static NSURL *YTKACEOpenLinkURLInText(NSString *text) {
    if (text.length == 0) return nil;
    NSDataDetector *detector = [NSDataDetector dataDetectorWithTypes:NSTextCheckingTypeLink error:nil];
    for (NSTextCheckingResult *match in [detector matchesInString:text options:0
                                                            range:NSMakeRange(0, text.length)]) {
        if (YTKACEOpenLinkIsYouTubeHost(match.URL.host)) return match.URL;
    }
    // A bare link without a scheme, like youtu.be/abc.
    NSString *trimmed = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSURL *guess = [NSURL URLWithString:[@"https://" stringByAppendingString:trimmed]];
    return YTKACEOpenLinkIsYouTubeHost(guess.host) ? guess : nil;
}

static id YTKACEOpenLinkCommand(NSURL *URL) {
    NSURLComponents *parts = [NSURLComponents componentsWithURL:URL resolvingAgainstBaseURL:NO];
    NSMutableDictionary<NSString *, NSString *> *query = [NSMutableDictionary dictionary];
    for (NSURLQueryItem *item in parts.queryItems) {
        if (item.value != nil) query[item.name] = item.value;
    }
    NSArray<NSString *> *path = [URL.path.pathComponents filteredArrayUsingPredicate:
        [NSPredicate predicateWithFormat:@"SELF != '/'"]];
    NSString *videoID = query[@"v"];
    if ([URL.host.lowercaseString isEqualToString:@"youtu.be"] && path.count >= 1) videoID = path[0];
    if (path.count >= 2 && [@[@"shorts", @"live", @"embed", @"v"] containsObject:path[0].lowercaseString]) {
        videoID = path[1];
    }
    id command = YTKACEOpenLinkMessage(@"YTICommand");
    if (command == nil) return nil;
    if (videoID.length == 11) {
        id endpoint = YTKACEOpenLinkMessage(@"YTIWatchEndpoint");
        if (!YTKACEOpenLinkSet(endpoint, videoID, @"videoId")) return nil;
        NSInteger start = YTKACEOpenLinkSeconds(query[@"t"] ?: query[@"start"]);
        if (start > 0) YTKACEOpenLinkSet(endpoint, @(start), @"startTimeSeconds");
        if (query[@"list"].length != 0) YTKACEOpenLinkSet(endpoint, query[@"list"], @"playlistId");
        return YTKACEOpenLinkSet(command, endpoint, @"watchEndpoint") ? command : nil;
    }
    NSString *browseID = nil;
    if (path.count >= 1 && [path[0].lowercaseString isEqualToString:@"playlist"] && query[@"list"].length != 0) {
        browseID = [@"VL" stringByAppendingString:query[@"list"]];
    } else if (path.count >= 2 && [path[0].lowercaseString isEqualToString:@"channel"] && [path[1] hasPrefix:@"UC"]) {
        browseID = path[1];
    }
    if (browseID == nil) return nil;
    id endpoint = YTKACEOpenLinkMessage(@"YTIBrowseEndpoint");
    if (!YTKACEOpenLinkSet(endpoint, browseID, @"browseId")) return nil;
    return YTKACEOpenLinkSet(command, endpoint, @"browseEndpoint") ? command : nil;
}

static UIViewController *YTKACEOpenLinkController(UIView *view) {
    for (UIResponder *responder = view; responder != nil; responder = responder.nextResponder) {
        if ([responder isKindOfClass:UIViewController.class]) return (UIViewController *)responder;
    }
    return view.window.rootViewController;
}

static BOOL YTKACEOpenLinkSend(id command, UIView *view, NSString *title) {
    Class eventClass = NSClassFromString(@"YTCommandResponderEvent");
    SEL eventSelector = @selector(eventWithCommand:fromView:displayTitle:firstResponder:);
    if (command != nil && [eventClass respondsToSelector:eventSelector]) {
        @try {
            id event = ((id (*)(id, SEL, id, id, id, id))objc_msgSend)(
                eventClass, eventSelector, command, view, title, YTKACEOpenLinkController(view));
            if (event != nil) {
                ((void (*)(id, SEL))objc_msgSend)(event, @selector(send));
                return YES;
            }
        } @catch (__unused NSException *exception) {
        }
    }
    return NO;
}

static void YTKACEOpenLinkURL(NSURL *URL, UIView *view) {
    if (YTKACEOpenLinkSend(YTKACEOpenLinkCommand(URL), view, nil)) {
        YTKACEDebugLog(@"openlink", @"sent command for %@", URL.absoluteString);
        return;
    }
    // Channel handles and anything else: hand the link to the app directly.
    id<UIApplicationDelegate> delegate = UIApplication.sharedApplication.delegate;
    if ([delegate respondsToSelector:@selector(application:openURL:options:)]) {
        [delegate application:UIApplication.sharedApplication openURL:URL options:@{}];
        YTKACEDebugLog(@"openlink", @"handed %@ to the app", URL.absoluteString);
    }
}

void YTKACEOpenYouTubeLink(NSURL *URL, UIView *view) {
    if (URL != nil) YTKACEOpenLinkURL(URL, view);
}

BOOL YTKACEOpenBrowsePage(NSString *browseID, NSString *params, NSString *query, UIView *view) {
    id command = YTKACEOpenLinkMessage(@"YTICommand");
    id endpoint = YTKACEOpenLinkMessage(@"YTIBrowseEndpoint");
    return YTKACEOpenLinkSet(endpoint, browseID, @"browseId") &&
        YTKACEOpenLinkSet(endpoint, params, @"params") &&
        YTKACEOpenLinkSet(endpoint, query, @"query") &&
        YTKACEOpenLinkSet(command, endpoint, @"browseEndpoint") &&
        YTKACEOpenLinkSend(command, view, query);
}

static void YTKACEOpenLinkAskForLink(UIView *view) {
    UIViewController *controller = YTKACEOpenLinkController(view);
    while (controller.presentedViewController != nil) controller = controller.presentedViewController;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:YTKACELocalized(@"Open Link")
        message:YTKACELocalized(@"Paste a YouTube link.") preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"youtube.com/watch?v=…";
        field.keyboardType = UIKeyboardTypeURL;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    __weak UIAlertController *weakAlert = alert;
    __weak UIView *weakView = view;
    [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Cancel")
                                              style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Open")
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *action) {
        NSURL *URL = YTKACEOpenLinkURLInText(weakAlert.textFields.firstObject.text);
        if (URL != nil) YTKACEOpenLinkURL(URL, weakView);
    }]];
    [controller presentViewController:alert animated:YES completion:nil];
}

@interface YTKACEOpenLinkTarget : NSObject <UIGestureRecognizerDelegate>
@end

@implementation YTKACEOpenLinkTarget

+ (instancetype)shared {
    static YTKACEOpenLinkTarget *target;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ target = [YTKACEOpenLinkTarget new]; });
    return target;
}

// Off: the hold never starts, so the button works as it normally does.
- (BOOL)gestureRecognizerShouldBegin:(__unused UIGestureRecognizer *)gesture {
    return YTKACEFeatureEnabled(@"YTKACE.Preference.Navigation.HoldSearchOpenLink");
}

- (void)held:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    UIView *view = gesture.view;
    UIPasteboard *board = UIPasteboard.generalPasteboard;
    NSURL *URL = nil;
    if (board.hasURLs && YTKACEOpenLinkIsYouTubeHost(board.URL.host)) URL = board.URL;
    if (URL == nil && board.hasStrings) URL = YTKACEOpenLinkURLInText(board.string);
    YTKACEDebugLog(@"openlink", @"held search, clipboard link=%@", URL.absoluteString ?: @"none");
    if (URL != nil) {
        [[UIImpactFeedbackGenerator.alloc initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
        YTKACEOpenLinkURL(URL, view);
    } else {
        YTKACEOpenLinkAskForLink(view);
    }
}

@end

void YTKACEAttachOpenLink(UIView *searchButton) {
    if (![searchButton isKindOfClass:UIView.class]) return;
    if (objc_getAssociatedObject(searchButton, YTKACEOpenLinkGestureKey) != nil) return;
    UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc]
        initWithTarget:YTKACEOpenLinkTarget.shared action:@selector(held:)];
    hold.minimumPressDuration = 0.45;
    hold.delegate = YTKACEOpenLinkTarget.shared;
    [searchButton addGestureRecognizer:hold];
    objc_setAssociatedObject(searchButton, YTKACEOpenLinkGestureKey, hold, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// Open Copied Link: when YouTube comes to the front with a new YouTube link
// on the clipboard, offer to open it. Each link is offered once.
static NSString *const YTKACECopiedLinkKey = @"YTKACE.OpenCopiedLink.Last";

static UIView *YTKACECopiedLinkHostView(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow) return window.rootViewController.view ?: window;
        }
    }
    return nil;
}

static void YTKACEOfferCopiedLink(void) {
    UIPasteboard *board = UIPasteboard.generalPasteboard;
    NSURL *URL = nil;
    if (board.hasURLs && YTKACEOpenLinkIsYouTubeHost(board.URL.host)) URL = board.URL;
    if (URL == nil && board.hasStrings) URL = YTKACEOpenLinkURLInText(board.string);
    if (URL == nil) return;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([URL.absoluteString isEqualToString:[defaults stringForKey:YTKACECopiedLinkKey]]) return;
    [defaults setObject:URL.absoluteString forKey:YTKACECopiedLinkKey];
    YTKACEDebugLog(@"openlink", @"copied link %@", URL.absoluteString);
    YTKACEShowYouTubeConfirmation(YTKACELocalized(@"Open Copied Link?"), URL.absoluteString,
                                  YTKACELocalized(@"Open"), ^{
        UIView *view = YTKACECopiedLinkHostView();
        if (view != nil) YTKACEOpenLinkURL(URL, view);
    });
}

void YTKACEWatchCopiedLinks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
                                                        object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(__unused NSNotification *note) {
            if (!YTKACEFeatureEnabled(@"YTKACE.Preference.Navigation.OpenCopiedLink")) return;
            // Only read the clipboard (which iOS may ask about) when it holds a link.
            UIPasteboard *board = UIPasteboard.generalPasteboard;
            NSSet *patterns = [NSSet setWithObject:UIPasteboardDetectionPatternProbableWebURL];
            [board detectPatternsForPatterns:patterns completionHandler:^(NSSet *found, NSError *error) {
                if (error != nil || found.count == 0) return;
                dispatch_async(dispatch_get_main_queue(), ^{ YTKACEOfferCopiedLink(); });
            }];
        }];
    });
}
