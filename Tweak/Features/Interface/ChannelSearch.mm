// Search in Channel: on channel pages YouTube's search button asks whether to
// search YouTube or just that channel. There are two ways to search a channel:
// YouTube's own search with the channel's @handle added, or a list of what
// YouTube's website finds in the channel. The app's own service can't do it.
#import "../../YTKACE.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"
#import "../../UI/OverlayButtonHost.h"
#import "../../Runtime/Hooking.h"
#import "../Downloads/DownloadLog.h"
#import "OpenLink.h"

#import <objc/message.h>
#import <objc/runtime.h>

static id YTKACESearchGet(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

typedef NS_ENUM(NSInteger, YTKACEChannelSearchStyle) {
    YTKACEChannelSearchOff = 0,
    YTKACEChannelSearchYouTube = 1,
    YTKACEChannelSearchWebsite = 2
};

static YTKACEChannelSearchStyle YTKACEChannelSearchMode(void) {
    if (!YTKACEMasterEnabled()) return YTKACEChannelSearchOff;
    return (YTKACEChannelSearchStyle)[YTKACEPreferenceObject(@"YTKACE.Preference.Navigation.ChannelSearch") integerValue];
}

static NSString *YTKACEChannelID(UIViewController *page) {
    NSString *browseID = YTKACESearchGet(page, @"browseIdentifier");
    return [browseID isKindOfClass:NSString.class] && [browseID hasPrefix:@"UC"] ? browseID : nil;
}

// The channel's @handle, from its header. The header is packed data, where the
// byte before a text is its length.
static NSString *YTKACEChannelHandle(UIViewController *page) {
    NSMutableArray<UIViewController *> *queue = [NSMutableArray arrayWithObject:page];
    while (queue.count != 0) {
        UIViewController *next = queue.firstObject;
        [queue removeObjectAtIndex:0];
        [queue addObjectsFromArray:next.childViewControllers];
        if (![NSStringFromClass(next.class) isEqualToString:@"YTPageHeaderViewController"]) continue;
        struct objc_ivar *ivar = class_getInstanceVariable(next.class, "_renderer");
        NSData *data = YTKACESearchGet(ivar != NULL ? object_getIvar(next, ivar) : nil, @"data");
        const unsigned char *bytes = (const unsigned char *)data.bytes;
        for (NSUInteger index = 1; index < data.length; index++) {
            const NSUInteger length = bytes[index - 1];
            if (bytes[index] != '@' || length < 4 || length > 31 || index + length > data.length) continue;
            NSString *text = [[NSString alloc] initWithBytes:bytes + index length:length encoding:NSUTF8StringEncoding];
            if ([text rangeOfString:@"^@[\\w.\\-·]+$" options:NSRegularExpressionSearch].location == 0) return text;
        }
    }
    return nil;
}

#pragma mark - Website list

@interface YTKACEChannelSearchList : UITableViewController <UISearchBarDelegate>
@property(nonatomic, copy) NSString *channelID;
@property(nonatomic, weak) UIView *source;
@property(nonatomic, strong) UISearchBar *bar;
@property(nonatomic, strong) NSMutableArray<NSDictionary *> *videos;
@property(nonatomic, copy) NSString *nextPage;
@property(nonatomic, copy) NSString *message;
@property(nonatomic) NSUInteger request;
@end

// Every value stored under a key, anywhere in the answer.
static void YTKACECollect(id node, NSString *key, NSMutableArray *found) {
    if ([node isKindOfClass:NSDictionary.class]) {
        for (NSString *name in (NSDictionary *)node) {
            if ([name isEqualToString:key]) [found addObject:node[name]];
            else YTKACECollect(node[name], key, found);
        }
    } else if ([node isKindOfClass:NSArray.class]) {
        for (id child in (NSArray *)node) YTKACECollect(child, key, found);
    }
}

static NSString *YTKACESearchText(id node) {
    if (![node isKindOfClass:NSDictionary.class]) return @"";
    if ([node[@"simpleText"] isKindOfClass:NSString.class]) return node[@"simpleText"];
    NSMutableString *text = [NSMutableString string];
    for (NSDictionary *run in node[@"runs"]) [text appendString:run[@"text"] ?: @""];
    return text;
}

@interface YTKACEChannelSearchCell : UITableViewCell
@property(nonatomic, strong) UIImageView *thumbnail;
@property(nonatomic, strong) UILabel *title, *detail, *length;
@property(nonatomic, strong) NSURLSessionTask *task;
@end

@implementation YTKACEChannelSearchCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)identifier {
    self = [super initWithStyle:style reuseIdentifier:identifier];
    self.backgroundColor = UIColor.clearColor;
    _thumbnail = [UIImageView new];
    _thumbnail.contentMode = UIViewContentModeScaleAspectFill;
    _thumbnail.backgroundColor = UIColor.secondarySystemFillColor;
    _thumbnail.layer.cornerRadius = 8.0;
    _thumbnail.clipsToBounds = YES;
    _title = [UILabel new];
    _title.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
    _title.numberOfLines = 3;
    _detail = [UILabel new];
    _detail.font = [UIFont systemFontOfSize:12.0];
    _detail.textColor = UIColor.secondaryLabelColor;
    _length = [UILabel new];
    _length.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
    _length.textColor = UIColor.whiteColor;
    _length.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.7];
    _length.textAlignment = NSTextAlignmentCenter;
    _length.layer.cornerRadius = 4.0;
    _length.clipsToBounds = YES;
    for (UIView *view in @[_thumbnail, _title, _detail, _length]) [self.contentView addSubview:view];
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    const CGFloat width = CGRectGetWidth(self.contentView.bounds), x = 180.0;
    self.thumbnail.frame = CGRectMake(12.0, 6.0, 156.0, 88.0);
    const CGFloat badge = [self.length sizeThatFits:CGSizeZero].width + 8.0;
    self.length.frame = CGRectMake(164.0 - badge, 73.0, badge, 17.0);
    const CGFloat height = MIN(56.0, [self.title sizeThatFits:CGSizeMake(width - x - 12.0, 0.0)].height);
    self.title.frame = CGRectMake(x, 8.0, width - x - 12.0, height);
    self.detail.frame = CGRectMake(x, 12.0 + height, width - x - 12.0, 16.0);
}
@end

@implementation YTKACEChannelSearchList

- (void)viewDidLoad {
    [super viewDidLoad];
    self.videos = [NSMutableArray array];
    self.tableView.rowHeight = 100.0;
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [self.tableView registerClass:YTKACEChannelSearchCell.class forCellReuseIdentifier:@"video"];
    self.bar = [UISearchBar new];
    self.bar.delegate = self;
    self.bar.placeholder = YTKACELocalized(@"Search Channel");
    self.navigationItem.titleView = self.bar;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(close)];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (self.videos.count == 0) [self.bar becomeFirstResponder];
}
- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

- (void)searchBarSearchButtonClicked:(UISearchBar *)bar {
    [bar resignFirstResponder];
    [self.videos removeAllObjects];
    self.nextPage = nil;
    self.message = nil;
    [self.tableView reloadData];
    [self load:@{@"browseId": self.channelID, @"params": @"EgZzZWFyY2jyBgQKAloA", @"query": bar.text ?: @""}];
}

- (void)load:(NSDictionary *)fields {
    const NSUInteger number = ++self.request;
    NSMutableDictionary *body = [fields mutableCopy];
    body[@"context"] = @{@"client": @{@"clientName": @"WEB", @"clientVersion": @"2.20261220.01.00",
        @"hl": NSLocale.preferredLanguages.firstObject ?: @"en", @"gl": NSLocale.currentLocale.countryCode ?: @"US"}};
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/browse?prettyPrint=false"]];
    request.HTTPMethod = @"POST";
    request.HTTPShouldHandleCookies = NO;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:@"Mozilla/5.0" forHTTPHeaderField:@"User-Agent"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [[NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        id answer = data != nil ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSMutableArray *found = [NSMutableArray array], *pages = [NSMutableArray array], *videos = [NSMutableArray array];
        YTKACECollect(answer, @"videoRenderer", found);
        YTKACECollect(answer, @"continuationItemRenderer", pages);
        for (NSDictionary *video in found) {
            if (![video[@"videoId"] isKindOfClass:NSString.class]) continue;
            NSString *views = YTKACESearchText(video[@"shortViewCountText"]), *age = YTKACESearchText(video[@"publishedTimeText"]);
            [videos addObject:@{@"id": video[@"videoId"], @"title": YTKACESearchText(video[@"title"]),
                @"length": YTKACESearchText(video[@"lengthText"]),
                @"detail": age.length != 0 ? [NSString stringWithFormat:@"%@ · %@", views, age] : views}];
        }
        NSMutableArray *tokens = [NSMutableArray array];
        if (found.count != 0) YTKACECollect(pages, @"token", tokens);
        YTKACEDebugLog(@"channelsearch", @"website %ld videos=%lu next=%d %@", (long)((NSHTTPURLResponse *)response).statusCode,
                          (unsigned long)videos.count, tokens.count != 0, error.localizedDescription ?: @"");
        dispatch_async(dispatch_get_main_queue(), ^{
            if (number != self.request) return;
            [self.videos addObjectsFromArray:videos];
            self.nextPage = tokens.lastObject;
            self.message = self.videos.count == 0 ? YTKACELocalized(@"No results") : nil;
            [self.tableView reloadData];
        });
    }] resume];
}

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(__unused NSInteger)section { return self.videos.count; }
- (NSString *)tableView:(UITableView *)table titleForHeaderInSection:(__unused NSInteger)section { return self.message; }

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    YTKACEChannelSearchCell *cell = [table dequeueReusableCellWithIdentifier:@"video" forIndexPath:path];
    NSDictionary *video = self.videos[path.row];
    cell.title.text = video[@"title"];
    cell.detail.text = video[@"detail"];
    cell.length.text = video[@"length"];
    cell.length.hidden = [video[@"length"] length] == 0;
    cell.thumbnail.image = nil;
    [cell.task cancel];
    NSURL *URL = [NSURL URLWithString:[NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", video[@"id"]]];
    __weak YTKACEChannelSearchCell *weakCell = cell;
    __block __weak NSURLSessionTask *weakTask;
    NSURLSessionTask *task = [NSURLSession.sharedSession dataTaskWithURL:URL completionHandler:^(NSData *data, __unused NSURLResponse *response, __unused NSError *error) {
        UIImage *image = data != nil ? [UIImage imageWithData:data] : nil;
        NSURLSessionTask *done = weakTask;
        dispatch_async(dispatch_get_main_queue(), ^{ if (image != nil && weakCell.task == done) weakCell.thumbnail.image = image; });
    }];
    weakTask = task;
    cell.task = task;
    [task resume];
    if (path.row + 5 >= (NSInteger)self.videos.count && self.nextPage != nil) {
        NSString *token = self.nextPage;
        self.nextPage = nil;
        [self load:@{@"continuation": token}];
    }
    return cell;
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    NSURL *URL = [NSURL URLWithString:[@"https://www.youtube.com/watch?v=" stringByAppendingString:self.videos[path.row][@"id"]]];
    UIView *source = self.source;
    [self dismissViewControllerAnimated:YES completion:^{ YTKACEOpenYouTubeLink(URL, source); }];
}

@end

#pragma mark - Button

static void YTKACEOpenNativeSearch(NSString *query, UIView *view) {
    SEL message = @selector(message);
    id command = ((id (*)(id, SEL))objc_msgSend)(NSClassFromString(@"YTICommand"), message);
    id endpoint = ((id (*)(id, SEL))objc_msgSend)(NSClassFromString(@"YTISearchEndpoint"), message);
    [endpoint setValue:query forKey:@"query"];
    [command setValue:endpoint forKey:@"searchEndpoint"];
    UIResponder *responder = view;
    while (responder != nil && ![responder isKindOfClass:UIViewController.class]) responder = responder.nextResponder;
    id event = ((id (*)(id, SEL, id, id, id, id))objc_msgSend)(NSClassFromString(@"YTCommandResponderEvent"),
        NSSelectorFromString(@"eventWithCommand:fromView:displayTitle:firstResponder:"), command, view, nil, responder);
    ((void (*)(id, SEL))objc_msgSend)(event, @selector(send));
}

static void YTKACEChannelSearchTapped(UIViewController *page) {
    NSString *channelID = YTKACEChannelID(page);
    if (channelID == nil) return;
    if (YTKACEChannelSearchMode() == YTKACEChannelSearchWebsite) {
        YTKACEChannelSearchList *list = [YTKACEChannelSearchList new];
        list.channelID = channelID;
        list.source = page.view;
        [page presentViewController:[[UINavigationController alloc] initWithRootViewController:list] animated:YES completion:nil];
        return;
    }
    NSString *handle = YTKACEChannelHandle(page);
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:YTKACELocalized(@"Search Channel")
        message:handle preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) { field.returnKeyType = UIReturnKeySearch; }];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Search") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        NSString *text = weakAlert.textFields.firstObject.text;
        if (text.length != 0) YTKACEOpenNativeSearch([NSString stringWithFormat:@"%@ %@", handle ?: @"", text], page.view);
    }]];
    [page presentViewController:alert animated:YES completion:nil];
}

// The page a top bar belongs to: one parent holds both.
static UIViewController *YTKACETopBarPage(UIView *view) {
    for (UIResponder *responder = view; responder != nil; responder = responder.nextResponder) {
        if (![NSStringFromClass(responder.class) isEqualToString:@"YTHeaderContentComboViewController"]) continue;
        for (UIViewController *child in ((UIViewController *)responder).childViewControllers) {
            if ([NSStringFromClass(child.class) isEqualToString:@"YTBrowseViewController"]) return child;
        }
    }
    return nil;
}

// On channel pages YouTube's own search button asks what to search.
static IMP OriginalSearchPressed;
static IMP OriginalHeaderButtonPressed;

static void YTKACEAskSearch(id receiver, SEL selector, UIView *button, IMP original) {
    UIViewController *page = YTKACEChannelSearchMode() != YTKACEChannelSearchOff && [button isKindOfClass:UIView.class] ? YTKACETopBarPage(button) : nil;
    if (YTKACEChannelID(page) == nil) {
        ((void (*)(id, SEL, id))original)(receiver, selector, button);
        return;
    }
    __weak UIViewController *weakPage = page;
    YTKACEPresentNativeSheet(nil, nil, button, @[
        @{@"title": YTKACELocalized(@"Search Channel"), @"icon": [UIImage systemImageNamed:@"person.crop.rectangle"],
          @"handler": ^{ if (weakPage != nil) YTKACEChannelSearchTapped(weakPage); }},
        @{@"title": YTKACELocalized(@"Search YouTube"), @"icon": [UIImage systemImageNamed:@"magnifyingglass"],
          @"handler": ^{ ((void (*)(id, SEL, id))original)(receiver, selector, button); }}
    ]);
}

static void YTKACESearchPressed(id receiver, SEL selector, UIView *button) {
    YTKACEAskSearch(receiver, selector, button, OriginalSearchPressed);
}

// Channel pages make their top bar buttons one way for all; the icon tells them apart.
static void YTKACEHeaderButtonPressed(id receiver, SEL selector, UIButton *button) {
    NSString *icon = [button isKindOfClass:UIButton.class] ? [button imageForState:UIControlStateNormal].accessibilityIdentifier : nil;
    if ([icon containsString:@"search"] || [button.accessibilityIdentifier containsString:@"search"]) {
        YTKACEAskSearch(receiver, selector, button, OriginalHeaderButtonPressed);
        return;
    }
    ((void (*)(id, SEL, id))OriginalHeaderButtonPressed)(receiver, selector, button);
}

__attribute__((constructor)) static void YTKACEInstallChannelSearch(void) {
    YTKACEInstallInstanceHook(@"YTHeaderViewController", @"didPressSearchButton:",
                              (IMP)YTKACESearchPressed, &OriginalSearchPressed);
    YTKACEInstallInstanceHook(@"YTHeaderContentComboViewController", @"didPressDynamicHeaderButton:",
                              (IMP)YTKACEHeaderButtonPressed, &OriginalHeaderButtonPressed);
}
