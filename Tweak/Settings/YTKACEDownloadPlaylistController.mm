#import "../Features/Interface/OpenLink.h"
#import "YTKACEDownloadPlaylistController.h"
#import "../Features/Downloads/DownloadPlaylists.h"
#import "../Features/Downloads/DownloadLog.h"
#import "../Runtime/Localization.h"
#import "../Runtime/Preferences.h"
#import "../UI/Notice.h"
#import "../UI/OverlayButtonHost.h"
#import "../YTKACE.h"

void YTKACEPromptForText(UIViewController *presenter, NSString *title, NSString *text,
                         NSString *actionTitle, void (^completion)(NSString *text)) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
        message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = text;
        field.placeholder = YTKACELocalized(@"Name");
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        field.autocapitalizationType = UITextAutocapitalizationTypeSentences;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Cancel")
                                              style:UIAlertActionStyleCancel handler:nil]];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:actionTitle style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *action) {
        NSString *value = [weakAlert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (value.length != 0) completion(value);
    }]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

static NSString *YTKACEFileDetails(NSURL *URL) {
    NSNumber *size = nil;
    NSDate *date = nil;
    [URL getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
    [URL getResourceValue:&date forKey:NSURLContentModificationDateKey error:nil];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    [parts addObject:[NSByteCountFormatter stringFromByteCount:size.longLongValue
                                                    countStyle:NSByteCountFormatterCountStyleFile]];
    if (URL.pathExtension.length != 0) [parts addObject:URL.pathExtension.uppercaseString];
    if (date != nil) {
        NSRelativeDateTimeFormatter *formatter = [NSRelativeDateTimeFormatter new];
        formatter.unitsStyle = NSRelativeDateTimeFormatterUnitsStyleAbbreviated;
        formatter.dateTimeStyle = NSRelativeDateTimeFormatterStyleNamed;
        NSDate *now = NSDate.date;
        [parts addObject:[formatter localizedStringForDate:[date earlierDate:now] relativeToDate:now]];
    }
    return [parts componentsJoinedByString:@" · "];
}

static UIImage *YTKACEPlaylistSymbol(NSString *name, CGFloat size) {
    UIImageSymbolConfiguration *configuration =
        [UIImageSymbolConfiguration configurationWithPointSize:size weight:UIImageSymbolWeightSemibold];
    return [UIImage systemImageNamed:name withConfiguration:configuration];
}

@interface YTKACEPlaylistItemCell : UITableViewCell
@property(nonatomic, strong) UIImageView *thumb;
@property(nonatomic, strong) UILabel *badge;
@property(nonatomic, strong) UILabel *title;
@property(nonatomic, strong) UILabel *channel;
@property(nonatomic, strong) UILabel *details;
@property(nonatomic, copy) NSURL *URL;
@end

@implementation YTKACEPlaylistItemCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (self == nil) return nil;
    self.backgroundColor = UIColor.clearColor;
    self.thumb = [UIImageView new];
    self.thumb.contentMode = UIViewContentModeScaleAspectFill;
    self.thumb.clipsToBounds = YES;
    self.thumb.layer.cornerRadius = 8.0;
    self.thumb.layer.cornerCurve = kCACornerCurveContinuous;
    self.badge = [UILabel new];
    self.badge.font = [UIFont monospacedDigitSystemFontOfSize:10.0 weight:UIFontWeightSemibold];
    self.badge.textColor = UIColor.whiteColor;
    self.badge.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.75];
    self.badge.textAlignment = NSTextAlignmentCenter;
    self.badge.layer.cornerRadius = 3.0;
    self.badge.layer.masksToBounds = YES;
    self.title = [UILabel new];
    self.title.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    self.title.numberOfLines = 2;
    self.channel = [UILabel new];
    self.channel.font = [UIFont systemFontOfSize:12.0];
    self.channel.textColor = UIColor.secondaryLabelColor;
    self.details = [UILabel new];
    self.details.font = [UIFont systemFontOfSize:12.0];
    self.details.textColor = UIColor.secondaryLabelColor;
    UIStackView *labels = [[UIStackView alloc] initWithArrangedSubviews:@[
        self.title, self.channel, self.details
    ]];
    labels.axis = UILayoutConstraintAxisVertical;
    labels.spacing = 2.0;
    for (UIView *view in @[self.thumb, labels]) {
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [self.contentView addSubview:view];
    }
    self.badge.translatesAutoresizingMaskIntoConstraints = NO;
    [self.thumb addSubview:self.badge];
    [NSLayoutConstraint activateConstraints:@[
        [self.thumb.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:14.0],
        [self.thumb.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
        [self.thumb.widthAnchor constraintEqualToConstant:128.0],
        [self.thumb.heightAnchor constraintEqualToConstant:72.0],
        [self.badge.trailingAnchor constraintEqualToAnchor:self.thumb.trailingAnchor constant:-4.0],
        [self.badge.bottomAnchor constraintEqualToAnchor:self.thumb.bottomAnchor constant:-4.0],
        [self.badge.heightAnchor constraintEqualToConstant:16.0],
        [labels.leadingAnchor constraintEqualToAnchor:self.thumb.trailingAnchor constant:12.0],
        [labels.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-6.0],
        [labels.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor]
    ]];
    return self;
}

- (void)applyURL:(NSURL *)URL surface:(UIColor *)surface {
    self.URL = URL;
    self.title.text = URL.lastPathComponent.stringByDeletingPathExtension;
    self.title.textColor = UIColor.labelColor;
    self.details.text = YTKACEFileDetails(URL);
    self.thumb.backgroundColor = surface;
    NSDictionary *info = YTKACECachedMediaInfo(URL);
    [self fillInfo:info];
    if (info == nil) {
        __weak YTKACEPlaylistItemCell *weakSelf = self;
        YTKACELoadMediaInfo(URL, ^(NSDictionary *loaded) {
            if ([weakSelf.URL isEqual:URL]) [weakSelf fillInfo:loaded];
        });
    }
}

- (void)fillInfo:(NSDictionary *)info {
    self.thumb.image = info[@"thumb"];
    NSString *channel = info[@"channel"];
    self.channel.text = channel;
    self.channel.hidden = channel.length == 0;
    NSTimeInterval duration = [info[@"duration"] doubleValue];
    self.badge.hidden = duration <= 0.0;
    NSString *time = [NSString stringWithFormat:@" %@ ", YTKACEMediaDurationText(duration)];
    if ([info[@"audio"] boolValue]) {
        NSTextAttachment *note = [NSTextAttachment new];
        note.image = [YTKACEPlaylistSymbol(@"music.note", 8.0)
            imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
        NSMutableAttributedString *text = [NSMutableAttributedString new];
        [text appendAttributedString:[[NSAttributedString alloc] initWithString:@" "]];
        [text appendAttributedString:[NSAttributedString attributedStringWithAttachment:note]];
        [text appendAttributedString:[[NSAttributedString alloc] initWithString:time]];
        self.badge.attributedText = text;
    } else {
        self.badge.text = time;
    }
}

@end

@interface YTKACEPlaylistAddController : UITableViewController
@property(nonatomic, copy) NSArray<NSURL *> *files;
@property(nonatomic, strong) NSMutableSet<NSURL *> *chosen;
@property(nonatomic, copy) void (^doneHandler)(NSArray<NSURL *> *chosen);
@end

@implementation YTKACEPlaylistAddController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = YTKACELocalized(@"Add videos");
    self.chosen = [NSMutableSet set];
    self.tableView.rowHeight = 88.0;
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.backgroundColor = YTKACEInterfaceBackgroundColor(self.traitCollection);
    [self.tableView registerClass:YTKACEPlaylistItemCell.class forCellReuseIdentifier:@"Item"];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemCancel target:self action:@selector(cancel)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:YTKACELocalized(@"Add") style:UIBarButtonItemStyleDone
               target:self action:@selector(done)];
    [self refreshDoneButton];
    if (self.files.count == 0) {
        UILabel *empty = [UILabel new];
        empty.text = YTKACELocalized(@"No Downloads");
        empty.textColor = UIColor.secondaryLabelColor;
        empty.textAlignment = NSTextAlignmentCenter;
        self.tableView.backgroundView = empty;
    }
}

- (void)refreshDoneButton {
    self.navigationItem.rightBarButtonItem.enabled = self.chosen.count != 0;
    self.navigationItem.rightBarButtonItem.title = self.chosen.count == 0
        ? YTKACELocalized(@"Add")
        : [NSString stringWithFormat:@"%@ (%lu)", YTKACELocalized(@"Add"),
              (unsigned long)self.chosen.count];
}

- (void)cancel {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)done {
    NSMutableArray<NSURL *> *ordered = [NSMutableArray array];
    for (NSURL *URL in self.files) {
        if ([self.chosen containsObject:URL]) [ordered addObject:URL];
    }
    void (^handler)(NSArray<NSURL *> *) = self.doneHandler;
    [self dismissViewControllerAnimated:YES completion:^{
        if (handler != nil) handler(ordered);
    }];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    (void)section;
    return (NSInteger)self.files.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    YTKACEPlaylistItemCell *cell = [tableView dequeueReusableCellWithIdentifier:@"Item"
                                                                   forIndexPath:indexPath];
    NSURL *URL = self.files[(NSUInteger)indexPath.row];
    [cell applyURL:URL surface:YTKACEInterfaceSurfaceColor(self.traitCollection)];
    cell.accessoryType = [self.chosen containsObject:URL]
        ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    cell.tintColor = YTKACEProgressScrubberTint();
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSURL *URL = self.files[(NSUInteger)indexPath.row];
    if ([self.chosen containsObject:URL]) {
        [self.chosen removeObject:URL];
    } else {
        [self.chosen addObject:URL];
    }
    [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
    [self refreshDoneButton];
}

@end

@interface YTKACEDownloadPlaylistController () <UITableViewDataSource, UITableViewDelegate,
                                                 UIGestureRecognizerDelegate>
@property(nonatomic, strong) YTKACEDownloadPlaylist *playlist;
@property(nonatomic, copy) NSArray<NSString *> *keys;
@property(nonatomic, copy) NSArray<NSURL *> *URLs;
@property(nonatomic, strong) UILabel *titleLabel;
@property(nonatomic, strong) UILabel *subtitleLabel;
@property(nonatomic, strong) UIButton *backButton;
@property(nonatomic, strong) UIButton *playButton;
@property(nonatomic, strong) UIButton *shuffleButton;
@property(nonatomic, strong) UIButton *moreButton;
@property(nonatomic, strong) UITableView *tableView;
@property(nonatomic, strong) UIView *emptyView;
@end

@implementation YTKACEDownloadPlaylistController

- (instancetype)initWithPlaylist:(YTKACEDownloadPlaylist *)playlist {
    self = [super initWithNibName:nil bundle:nil];
    if (self != nil) self.playlist = playlist;
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (UIButton *)pillWithTitle:(NSString *)title symbol:(NSString *)symbol action:(SEL)action {
    UIButtonConfiguration *configuration = [UIButtonConfiguration filledButtonConfiguration];
    configuration.title = title;
    configuration.image = YTKACEPlaylistSymbol(symbol, 13.0);
    configuration.imagePadding = 6.0;
    configuration.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    configuration.contentInsets = NSDirectionalEdgeInsetsMake(9.0, 16.0, 9.0, 16.0);
    configuration.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *attributes) {
        NSMutableDictionary *updated = [attributes mutableCopy];
        updated[NSFontAttributeName] = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
        return updated;
    };
    UIButton *button = [UIButton buttonWithConfiguration:configuration primaryAction:nil];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.accessibilityIdentifier = @"YTKACEDownloadPlaylist";

    self.backButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.backButton setImage:YTKACEPlaylistSymbol(@"chevron.left", 17.0) forState:UIControlStateNormal];
    self.backButton.accessibilityLabel = YTKACELocalized(@"Back");
    self.backButton.layer.cornerRadius = 18.0;
    [self.backButton addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
    self.titleLabel = [UILabel new];
    self.titleLabel.font = [UIFont systemFontOfSize:22.0 weight:UIFontWeightBold];
    self.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.subtitleLabel = [UILabel new];
    self.subtitleLabel.font = [UIFont systemFontOfSize:13.0];
    self.subtitleLabel.textColor = UIColor.secondaryLabelColor;
    self.moreButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.moreButton setImage:YTKACEPlaylistSymbol(@"ellipsis", 17.0) forState:UIControlStateNormal];
    self.moreButton.accessibilityLabel = YTKACELocalized(@"More");
    [self.moreButton addTarget:self action:@selector(showMenu) forControlEvents:UIControlEventTouchUpInside];
    self.playButton = [self pillWithTitle:YTKACELocalized(@"Play all") symbol:@"play.fill"
                                   action:@selector(playAll)];
    self.shuffleButton = [self pillWithTitle:YTKACELocalized(@"Shuffle") symbol:@"shuffle"
                                      action:@selector(shuffleAll)];

    UIStackView *pills = [[UIStackView alloc] initWithArrangedSubviews:@[
        self.playButton, self.shuffleButton, [UIView new]
    ]];
    pills.spacing = 8.0;
    pills.alignment = UIStackViewAlignmentCenter;

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.rowHeight = 88.0;
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.allowsSelectionDuringEditing = YES;
    [self.tableView registerClass:YTKACEPlaylistItemCell.class forCellReuseIdentifier:@"Item"];
    [self.tableView setEditing:YES animated:NO];
    UILongPressGestureRecognizer *press = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(rowPressed:)];
    press.minimumPressDuration = 0.35;
    press.delegate = self;
    [self.tableView addGestureRecognizer:press];

    UILabel *emptyLabel = [UILabel new];
    emptyLabel.text = YTKACELocalized(@"No videos in this playlist");
    emptyLabel.textColor = UIColor.secondaryLabelColor;
    emptyLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    UIButton *addButton = [self pillWithTitle:YTKACELocalized(@"Add videos") symbol:@"plus"
                                       action:@selector(addVideos)];
    UIStackView *empty = [[UIStackView alloc] initWithArrangedSubviews:@[emptyLabel, addButton]];
    empty.axis = UILayoutConstraintAxisVertical;
    empty.alignment = UIStackViewAlignmentCenter;
    empty.spacing = 14.0;
    self.emptyView = empty;

    for (UIView *view in @[self.backButton, self.titleLabel, self.moreButton, self.subtitleLabel,
                           pills, self.tableView, empty]) {
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:view];
    }
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.backButton.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8.0],
        [self.backButton.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8.0],
        [self.backButton.widthAnchor constraintEqualToConstant:36.0],
        [self.backButton.heightAnchor constraintEqualToConstant:36.0],
        [self.titleLabel.centerYAnchor constraintEqualToAnchor:self.backButton.centerYAnchor],
        [self.titleLabel.leadingAnchor constraintEqualToAnchor:self.backButton.trailingAnchor constant:8.0],
        [self.moreButton.centerYAnchor constraintEqualToAnchor:self.backButton.centerYAnchor],
        [self.moreButton.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.titleLabel.trailingAnchor
                                                                   constant:8.0],
        [self.moreButton.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-8.0],
        [self.moreButton.widthAnchor constraintEqualToConstant:40.0],
        [self.moreButton.heightAnchor constraintEqualToConstant:40.0],
        [self.subtitleLabel.topAnchor constraintEqualToAnchor:self.backButton.bottomAnchor constant:6.0],
        [self.subtitleLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16.0],
        [self.subtitleLabel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16.0],
        [pills.topAnchor constraintEqualToAnchor:self.subtitleLabel.bottomAnchor constant:10.0],
        [pills.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:14.0],
        [pills.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-14.0],
        [self.tableView.topAnchor constraintEqualToAnchor:pills.bottomAnchor constant:10.0],
        [self.tableView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.tableView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [empty.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [empty.centerYAnchor constraintEqualToAnchor:self.tableView.centerYAnchor constant:-40.0]
    ]];
    [self.titleLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow
                                                     forAxis:UILayoutConstraintAxisHorizontal];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(libraryChanged:)
        name:@"YTKACEDownloadLibraryChanged" object:nil];
    [self applyTheme];
    [self reload];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if ([self.traitCollection hasDifferentColorAppearanceComparedToTraitCollection:previousTraitCollection]) {
        [self applyTheme];
        [self.tableView reloadData];
    }
}

- (void)applyTheme {
    UIColor *background = YTKACEInterfaceBackgroundColor(self.traitCollection);
    self.view.backgroundColor = background;
    self.tableView.backgroundColor = background;
    self.backButton.backgroundColor = UIColor.tertiarySystemFillColor;
    self.backButton.tintColor = UIColor.labelColor;
    self.moreButton.tintColor = UIColor.labelColor;
    self.titleLabel.textColor = UIColor.labelColor;
    UIButtonConfiguration *play = self.playButton.configuration;
    play.baseBackgroundColor = UIColor.labelColor;
    play.baseForegroundColor = background;
    self.playButton.configuration = play;
    UIButtonConfiguration *shuffle = self.shuffleButton.configuration;
    shuffle.baseBackgroundColor = UIColor.tertiarySystemFillColor;
    shuffle.baseForegroundColor = UIColor.labelColor;
    self.shuffleButton.configuration = shuffle;
}

- (void)libraryChanged:(NSNotification *)notification {
    (void)notification;
    dispatch_async(dispatch_get_main_queue(), ^{ [self reload]; });
}

- (void)reload {
    YTKACEDownloadPlaylistStore *store = YTKACEDownloadPlaylistStore.sharedStore;
    if ([store playlistWithIdentifier:self.playlist.identifier] == nil) {
        [self close];
        return;
    }
    NSDictionary<NSString *, NSURL *> *library = [store libraryFilesByKey];
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    NSMutableArray<NSURL *> *URLs = [NSMutableArray array];
    long long bytes = 0;
    for (NSString *key in self.playlist.items) {
        NSURL *URL = [store URLForKey:key library:library];
        if (URL == nil || [URLs containsObject:URL]) continue;
        [keys addObject:key];
        [URLs addObject:URL];
        NSNumber *size = nil;
        [URL getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
        bytes += size.longLongValue;
    }
    self.keys = keys;
    self.URLs = URLs;
    self.titleLabel.text = self.playlist.title;
    NSString *count = [NSString stringWithFormat:YTKACELocalized(@"%lu videos"),
                       (unsigned long)URLs.count];
    if (self.playlist.downloaded && self.playlist.items.count > URLs.count) {
        count = [NSString stringWithFormat:@"%lu / %lu", (unsigned long)URLs.count,
                 (unsigned long)self.playlist.items.count];
    }
    self.subtitleLabel.text = URLs.count == 0 ? count : [NSString stringWithFormat:@"%@ · %@", count,
        [NSByteCountFormatter stringFromByteCount:bytes countStyle:NSByteCountFormatterCountStyleFile]];
    self.emptyView.hidden = URLs.count != 0;
    self.playButton.enabled = URLs.count != 0;
    self.shuffleButton.enabled = URLs.count > 1;
    [self.tableView reloadData];
}

- (void)close {
    dispatch_block_t handler = self.closeHandler;
    self.closeHandler = nil;
    if (handler != nil) handler();
}

- (void)playAll {
    if (self.URLs.count == 0 || self.playHandler == nil) return;
    self.playHandler(self.URLs, 0, self.playlist.title);
}

- (void)shuffleAll {
    if (self.URLs.count == 0 || self.playHandler == nil) return;
    NSMutableArray<NSURL *> *queue = [self.URLs mutableCopy];
    for (NSInteger index = (NSInteger)queue.count - 1; index > 0; index--) {
        [queue exchangeObjectAtIndex:(NSUInteger)index
                   withObjectAtIndex:(NSUInteger)arc4random_uniform((uint32_t)index + 1)];
    }
    self.playHandler(queue, 0, self.playlist.title);
}

- (void)addVideos {
    YTKACEDownloadPlaylistStore *store = YTKACEDownloadPlaylistStore.sharedStore;
    NSSet<NSString *> *existing = [NSSet setWithArray:self.playlist.items];
    NSMutableArray<NSURL *> *files = [NSMutableArray array];
    for (NSURL *URL in YTKACEDownloadedMediaFiles(@[@"Video", @"Audio", @"Shorts"])) {
        if (![existing containsObject:[store keyForURL:URL]]) [files addObject:URL];
    }
    [files sortUsingComparator:^NSComparisonResult(NSURL *left, NSURL *right) {
        NSDate *leftDate = nil;
        NSDate *rightDate = nil;
        [left getResourceValue:&leftDate forKey:NSURLContentModificationDateKey error:nil];
        [right getResourceValue:&rightDate forKey:NSURLContentModificationDateKey error:nil];
        return [rightDate ?: NSDate.distantPast compare:leftDate ?: NSDate.distantPast];
    }];
    YTKACEPlaylistAddController *picker =
        [[YTKACEPlaylistAddController alloc] initWithStyle:UITableViewStylePlain];
    picker.files = files;
    YTKACEDownloadPlaylist *playlist = self.playlist;
    picker.doneHandler = ^(NSArray<NSURL *> *chosen) {
        NSMutableArray<NSString *> *keys = [NSMutableArray array];
        for (NSURL *URL in chosen) [keys addObject:[store keyForURL:URL]];
        [store addKeys:keys toPlaylist:playlist];
    };
    UINavigationController *navigation =
        [[UINavigationController alloc] initWithRootViewController:picker];
    navigation.overrideUserInterfaceStyle = self.traitCollection.userInterfaceStyle;
    [self presentViewController:navigation animated:YES completion:nil];
}

- (void)showMenu {
    YTKACEDownloadPlaylistStore *store = YTKACEDownloadPlaylistStore.sharedStore;
    YTKACEDownloadPlaylist *playlist = self.playlist;
    __weak YTKACEDownloadPlaylistController *weakSelf = self;
    NSMutableArray<NSDictionary *> *actions = [NSMutableArray array];
    [actions addObject:@{@"title": YTKACELocalized(@"Add videos"),
                         @"icon": YTKACEPlaylistSymbol(@"plus", 17.0),
                         @"handler": ^{ [weakSelf addVideos]; }}];
    [actions addObject:@{@"title": YTKACELocalized(@"Rename"),
                         @"icon": YTKACEPlaylistSymbol(@"pencil", 17.0),
                         @"handler": ^{
        YTKACEDownloadPlaylistController *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        YTKACEPromptForText(strongSelf, YTKACELocalized(@"Rename"), playlist.title,
                            YTKACELocalized(@"Save"), ^(NSString *text) {
            [store renamePlaylist:playlist title:text];
        });
    }}];
    NSString *youtubeID = playlist.youtubeID;
    if (youtubeID.length != 0 && ![youtubeID hasPrefix:@"list:"]) {
        [actions addObject:@{@"title": YTKACELocalized(@"Open playlist in YouTube"),
                             @"icon": YTKACEPlaylistSymbol(@"play.rectangle", 17.0),
                             @"handler": ^{
            NSString *link = [NSString stringWithFormat:
                @"https://www.youtube.com/playlist?list=%@", youtubeID];
            YTKACEOpenYouTubeLink([NSURL URLWithString:link], weakSelf.view);
        }}];
    }
    [actions addObject:@{@"title": YTKACELocalized(@"Delete playlist"),
                         @"subtitle": YTKACELocalized(@"Downloads are kept"),
                         @"icon": YTKACEPlaylistSymbol(@"trash", 17.0),
                         @"handler": ^{
        YTKACEShowYouTubeConfirmation(YTKACELocalized(@"Delete playlist"),
            [NSString stringWithFormat:YTKACELocalized(@"Delete \"%@\"? Downloads are kept."),
                playlist.title],
            YTKACELocalized(@"Delete"), ^{ [store deletePlaylist:playlist]; });
    }}];
    NSArray<NSURL *> *URLs = self.URLs;
    if (URLs.count != 0) {
        [actions addObject:@{@"title": YTKACELocalized(@"Delete playlist and downloads"),
                             @"icon": YTKACEPlaylistSymbol(@"trash.fill", 17.0),
                             @"handler": ^{
            YTKACEShowYouTubeConfirmation(YTKACELocalized(@"Delete playlist and downloads"),
                [NSString stringWithFormat:YTKACELocalized(@"Delete \"%@\" and its %lu downloads?"),
                    playlist.title, (unsigned long)URLs.count],
                YTKACELocalized(@"Delete"), ^{
                    [store deletePlaylist:playlist];
                    for (NSURL *URL in URLs) YTKACEDeleteDownloadedFile(URL);
                });
        }}];
    }
    YTKACEPresentNativeSheet(playlist.title, nil, self.moreButton, actions);
}

// Holding the drag handle reorders; the menu is for the rest of the row.
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    CGPoint point = [gestureRecognizer locationInView:self.tableView];
    NSIndexPath *path = [self.tableView indexPathForRowAtPoint:point];
    UITableViewCell *cell = path == nil ? nil : [self.tableView cellForRowAtIndexPath:path];
    if (cell == nil) return NO;
    return CGRectContainsPoint(cell.contentView.bounds,
                               [gestureRecognizer locationInView:cell.contentView]);
}

- (void)rowPressed:(UILongPressGestureRecognizer *)press {
    if (press.state != UIGestureRecognizerStateBegan) return;
    NSIndexPath *path = [self.tableView indexPathForRowAtPoint:[press locationInView:self.tableView]];
    if (path == nil || (NSUInteger)path.row >= self.URLs.count) return;
    [[UIImpactFeedbackGenerator.alloc initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    NSURL *URL = self.URLs[(NSUInteger)path.row];
    NSString *key = self.keys[(NSUInteger)path.row];
    YTKACEDownloadPlaylistStore *store = YTKACEDownloadPlaylistStore.sharedStore;
    YTKACEDownloadPlaylist *playlist = self.playlist;
    __weak YTKACEDownloadPlaylistController *weakSelf = self;
    NSInteger row = path.row;
    YTKACEPresentNativeSheet(URL.lastPathComponent.stringByDeletingPathExtension, nil,
        [self.tableView cellForRowAtIndexPath:path] ?: self.tableView, @[
        @{@"title": YTKACELocalized(@"Play"),
          @"icon": YTKACEPlaylistSymbol(@"play", 17.0),
          @"handler": ^{
              YTKACEDownloadPlaylistController *strongSelf = weakSelf;
              if (strongSelf.playHandler != nil && (NSUInteger)row < strongSelf.URLs.count) {
                  strongSelf.playHandler(strongSelf.URLs, row, playlist.title);
              }
          }},
        @{@"title": YTKACELocalized(@"Remove from playlist"),
          @"icon": YTKACEPlaylistSymbol(@"minus.circle", 17.0),
          @"handler": ^{ [store removeKey:key fromPlaylist:playlist]; }},
        @{@"title": YTKACELocalized(@"Delete download"),
          @"icon": YTKACEPlaylistSymbol(@"trash", 17.0),
          @"handler": ^{
              YTKACEShowYouTubeConfirmation(YTKACELocalized(@"Delete download"),
                  URL.lastPathComponent.stringByDeletingPathExtension,
                  YTKACELocalized(@"Delete"), ^{ YTKACEDeleteDownloadedFile(URL); });
          }}
    ]);
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    (void)section;
    return (NSInteger)self.URLs.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    YTKACEPlaylistItemCell *cell = [tableView dequeueReusableCellWithIdentifier:@"Item"
                                                                   forIndexPath:indexPath];
    [cell applyURL:self.URLs[(NSUInteger)indexPath.row]
           surface:YTKACEInterfaceSurfaceColor(self.traitCollection)];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.playHandler != nil) {
        self.playHandler(self.URLs, indexPath.row, self.playlist.title);
    }
}

- (BOOL)tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView;
    (void)indexPath;
    return YES;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView
           editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView;
    (void)indexPath;
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)tableView shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView;
    (void)indexPath;
    return NO;
}

- (void)tableView:(UITableView *)tableView
    moveRowAtIndexPath:(NSIndexPath *)source
           toIndexPath:(NSIndexPath *)destination {
    (void)tableView;
    NSMutableArray<NSString *> *keys = [self.keys mutableCopy];
    NSMutableArray<NSURL *> *URLs = [self.URLs mutableCopy];
    NSString *key = keys[(NSUInteger)source.row];
    NSURL *URL = URLs[(NSUInteger)source.row];
    [keys removeObjectAtIndex:(NSUInteger)source.row];
    [URLs removeObjectAtIndex:(NSUInteger)source.row];
    [keys insertObject:key atIndex:(NSUInteger)destination.row];
    [URLs insertObject:URL atIndex:(NSUInteger)destination.row];
    self.keys = keys;
    self.URLs = URLs;
    // Videos of a playlist download that aren't saved yet stay at the end.
    NSMutableArray<NSString *> *items = [keys mutableCopy];
    for (NSString *item in self.playlist.items) {
        if (![items containsObject:item]) [items addObject:item];
    }
    [YTKACEDownloadPlaylistStore.sharedStore setItems:items forPlaylist:self.playlist];
}

@end
