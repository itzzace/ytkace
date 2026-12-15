#import "YTKACEExperimentsController.h"
#import "YTKACERootOptionsController.h"
#import "YTKACESettingsPages.h"
#import "../Features/Experiments/ExperimentFlags.h"
#import "../Runtime/Preferences.h"
#import "../Runtime/Localization.h"
#import "../UI/Assets.h"
#import "../UI/Notice.h"

#import <objc/message.h>

typedef NS_ENUM(NSInteger, YTKACEExperimentSection) {
    YTKACEExperimentSectionStatus,
    YTKACEExperimentSectionChanged,
    YTKACEExperimentSectionAll,
    YTKACEExperimentSectionCount
};

@interface YTKACEExperimentsController () <UISearchResultsUpdating>
@property(nonatomic, strong) NSArray<NSDictionary *> *flags;
@property(nonatomic, strong) NSArray<NSDictionary *> *shown;
@property(nonatomic, strong) NSArray<NSDictionary *> *changed;
@property(nonatomic, strong) NSMutableDictionary<NSString *, id> *youtubeValues;
@property(nonatomic, strong) UISearchController *search;
@property(nonatomic) NSUInteger topic;
@property(nonatomic, strong) NSArray<UIButton *> *chips;
@end

// Topic chips over the list. A flag belongs to a topic when its name has one
// of the words.
static NSArray<NSDictionary *> *YTKACEExperimentTopics(void) {
    return @[
        @{@"title": @"All", @"words": @[]},
        @{@"title": @"Shorts", @"words": @[@"shorts", @"reel"]},
        @{@"title": @"Player", @"words": @[@"player", @"playback", @"watch", @"video", @"pip", @"caption",
                                           @"quality", @"miniplayer", @"fullscreen", @"scrub", @"autoplay"]},
        @{@"title": @"Home & Feed", @"words": @[@"home", @"feed", @"browse", @"shelf", @"guide"]},
        @{@"title": @"Search", @"words": @[@"search"]},
        @{@"title": @"Comments", @"words": @[@"comment"]},
        @{@"title": @"Ads", @"words": @[@"ads", @"advert", @"promo", @"sponsor"]},
        @{@"title": @"Glass & Tabs", @"words": @[@"glass", @"floaty", @"pivotbar", @"tabbar", @"navigationbar"]},
    ];
}

static BOOL YTKACENameHasAny(NSString *name, NSArray<NSString *> *words) {
    if (words.count == 0) return YES;
    for (NSString *word in words) {
        if ([name containsString:word]) return YES;
    }
    return NO;
}

@implementation YTKACEExperimentsController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = YTKACELocalized(@"Experiments");
    self.tableView.cellLayoutMarginsFollowReadableWidth = NO;
    self.tableView.estimatedRowHeight = 56.0;
    if (@available(iOS 15.0, *)) self.tableView.sectionHeaderTopPadding = 0.0;
    self.youtubeValues = [NSMutableDictionary dictionary];
    self.flags = YTKACEExperimentFlags();

    self.search = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.search.searchResultsUpdater = self;
    self.search.obscuresBackgroundDuringPresentation = NO;
    self.search.hidesNavigationBarDuringPresentation = NO;
    self.search.searchBar.placeholder = YTKACELocalized(@"Search flags");
    self.search.searchBar.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.search.searchBar.autocorrectionType = UITextAutocorrectionTypeNo;
    self.navigationItem.searchController = self.search;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    // In the navigation bar, not the bottom toolbar, so the restart notice
    // at the bottom isn't covered.
    if (@available(iOS 16.0, *)) {
        self.navigationItem.preferredSearchBarPlacement = UINavigationItemSearchBarPlacementStacked;
    }
    SEL toolbar = NSSelectorFromString(@"setSearchBarPlacementAllowsToolbarIntegration:");
    if ([self.navigationItem respondsToSelector:toolbar]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(self.navigationItem, toolbar, NO);
    }
    self.definesPresentationContext = YES;
    [self buildChips];
    [self reload];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.navigationController setNavigationBarHidden:NO animated:NO];
    YTKACEApplyAppearance(self);
    self.tableView.backgroundColor = YTKACEInterfaceBackgroundColor(self.traitCollection);
    [self.tableView reloadData];
}

- (void)buildChips {
    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 0, 320, 48)];
    scroll.showsHorizontalScrollIndicator = NO;
    scroll.contentInset = UIEdgeInsetsMake(0, 16, 0, 16);
    NSMutableArray *chips = [NSMutableArray array];
    CGFloat x = 0.0;
    NSArray *topics = YTKACEExperimentTopics();
    for (NSUInteger index = 0; index < topics.count; index++) {
        UIButton *chip = [UIButton buttonWithType:UIButtonTypeCustom];
        [chip setTitle:YTKACELocalized(topics[index][@"title"]) forState:UIControlStateNormal];
        chip.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium];
        chip.layer.cornerRadius = 15.0;
        chip.tag = (NSInteger)index;
        [chip addTarget:self action:@selector(chipTapped:) forControlEvents:UIControlEventTouchUpInside];
        CGFloat width = ceil([chip.titleLabel.text sizeWithAttributes:@{NSFontAttributeName: chip.titleLabel.font}].width) + 28.0;
        chip.frame = CGRectMake(x, 9.0, width, 30.0);
        x += CGRectGetWidth(chip.bounds) + 8.0;
        [scroll addSubview:chip];
        [chips addObject:chip];
    }
    scroll.contentSize = CGSizeMake(x - 8.0, 48.0);
    self.chips = chips;
    self.tableView.tableHeaderView = scroll;
    [self styleChips];
}

- (void)styleChips {
    for (UIButton *chip in self.chips) {
        BOOL on = (NSUInteger)chip.tag == self.topic;
        chip.backgroundColor = on ? UIColor.labelColor : UIColor.tertiarySystemFillColor;
        [chip setTitleColor:on ? UIColor.systemBackgroundColor : UIColor.labelColor forState:UIControlStateNormal];
    }
}

- (void)chipTapped:(UIButton *)chip {
    self.topic = (NSUInteger)chip.tag;
    [self styleChips];
    [self reload];
}

- (void)reload {
    NSDictionary *overrides = YTKACEExperimentOverrides();
    NSMutableArray *changed = [NSMutableArray array];
    for (NSDictionary *flag in self.flags) {
        if (overrides[flag[@"key"]] != nil) [changed addObject:flag];
    }
    // An override whose flag YouTube no longer has still shows, so it can be removed.
    for (NSString *key in overrides) {
        if ([[changed valueForKey:@"key"] containsObject:key]) continue;
        NSRange dot = [key rangeOfString:@"."];
        NSString *name = dot.location == NSNotFound ? key : [key substringFromIndex:dot.location + 1];
        [changed addObject:@{@"key": key, @"name": name, @"source": @"", @"locked": @NO, @"missing": @YES}];
    }
    self.changed = changed;
    NSString *query = [self.search.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    // Words in any order, so "tab glass" finds ...LiquidGlass...Tab...
    NSArray *words = [query.lowercaseString componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSArray *topicWords = YTKACEExperimentTopics()[self.topic][@"words"];
    NSMutableArray *matches = [NSMutableArray array];
    for (NSDictionary *flag in self.flags) {
        NSString *name = [flag[@"name"] lowercaseString];
        // Android-only flags do nothing on iPhone; ones that also name iOS stay.
        NSString *original = flag[@"name"];
        if ([name containsString:@"android"] && ![original containsString:@"Ios"] &&
            ![original containsString:@"IOS"] && ![original hasPrefix:@"ios"]) {
            continue;
        }
        if (!YTKACENameHasAny(name, topicWords)) continue;
        BOOL all = YES;
        for (NSString *word in words) {
            if (word.length && ![name containsString:word]) { all = NO; break; }
        }
        if (all) [matches addObject:flag];
    }
    self.shown = matches;
    [self.tableView reloadData];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    (void)searchController;
    [self reload];
}

- (NSNumber *)youtubeValueFor:(NSString *)key {
    id cached = self.youtubeValues[key];
    if (cached == nil) {
        cached = YTKACEExperimentYouTubeValue(key) ?: (id)NSNull.null;
        self.youtubeValues[key] = cached;
    }
    return [cached isKindOfClass:NSNumber.class] ? cached : nil;
}

- (NSString *)onOff:(NSNumber *)value {
    return YTKACELocalized(value.boolValue ? @"On" : @"Off");
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    return YTKACEExperimentSectionCount;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    switch (section) {
        case YTKACEExperimentSectionStatus:
            return YTKACEExperimentsPaused() && YTKACEExperimentOverrides().count ? 1 : 0;
        case YTKACEExperimentSectionChanged: return self.changed.count ? (NSInteger)self.changed.count + 1 : 0;
        default: return (NSInteger)self.shown.count;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    if (section == YTKACEExperimentSectionChanged && self.changed.count) {
        return YTKACELocalized(@"Changed");
    }
    if (section == YTKACEExperimentSectionAll) {
        NSString *title = self.topic == 0 ? @"All Flags" : YTKACEExperimentTopics()[self.topic][@"title"];
        return [NSString stringWithFormat:@"%@ (%lu)", YTKACELocalized(title), (unsigned long)self.shown.count];
    }
    return nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    (void)tableView;
    if (section == YTKACEExperimentSectionStatus) {
        return YTKACELocalized(@"YouTube's test features. Changes apply after YouTube restarts. Flags YTKACE uses are locked.");
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"flag"];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"flag"];
        cell.textLabel.numberOfLines = 2;
        cell.textLabel.lineBreakMode = NSLineBreakByCharWrapping;
        cell.detailTextLabel.font = [UIFont systemFontOfSize:12.0];
    }
    cell.backgroundColor = YTKACEInterfaceBackgroundColor(self.traitCollection);
    cell.textLabel.font = [UIFont systemFontOfSize:14.0];
    cell.textLabel.lineBreakMode = NSLineBreakByCharWrapping;
    cell.textLabel.numberOfLines = 2;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.textLabel.textAlignment = NSTextAlignmentNatural;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.detailTextLabel.text = nil;
    cell.accessoryView = nil;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;

    if (indexPath.section == YTKACEExperimentSectionStatus) {
        cell.textLabel.text = YTKACELocalized(@"Turned off because YouTube didn't open. Tap to turn back on.");
        cell.textLabel.textColor = UIColor.systemOrangeColor;
        cell.textLabel.lineBreakMode = NSLineBreakByWordWrapping;
        cell.textLabel.numberOfLines = 0;
        return cell;
    }
    if (indexPath.section == YTKACEExperimentSectionChanged && indexPath.row == (NSInteger)self.changed.count) {
        cell.textLabel.text = YTKACELocalized(@"Reset All");
        cell.textLabel.font = [UIFont systemFontOfSize:17.0];
        cell.textLabel.textColor = UIColor.systemRedColor;
        return cell;
    }
    NSDictionary *flag = indexPath.section == YTKACEExperimentSectionChanged
        ? self.changed[(NSUInteger)indexPath.row] : self.shown[(NSUInteger)indexPath.row];
    NSString *key = flag[@"key"];
    NSNumber *override = YTKACEExperimentOverrides()[key];
    BOOL locked = [flag[@"locked"] boolValue];
    cell.textLabel.text = flag[@"name"];

    NSMutableArray *details = [NSMutableArray array];
    if ([flag[@"source"] length]) [details addObject:flag[@"source"]];
    if ([flag[@"missing"] boolValue]) {
        [details addObject:YTKACELocalized(@"Not in this YouTube version")];
    } else if (locked) {
        [details addObject:YTKACELocalized(@"Used by YTKACE")];
    } else {
        NSNumber *youtube = [self youtubeValueFor:key];
        if (youtube != nil) {
            [details addObject:[NSString stringWithFormat:@"%@: %@", YTKACELocalized(@"YouTube"), [self onOff:youtube]]];
        }
    }
    cell.detailTextLabel.text = [details componentsJoinedByString:@" · "];

    UILabel *value = [UILabel new];
    value.font = [UIFont systemFontOfSize:15.0];
    if (locked) {
        value.text = YTKACELocalized(@"Locked");
        value.textColor = UIColor.tertiaryLabelColor;
        cell.textLabel.textColor = UIColor.secondaryLabelColor;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if (override != nil) {
        value.text = [self onOff:override];
        value.textColor = YTKACEAccentColor();
    } else {
        value.text = YTKACELocalized(@"Default");
        value.textColor = UIColor.secondaryLabelColor;
    }
    [value sizeToFit];
    cell.accessoryView = value;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
    if (indexPath.section == YTKACEExperimentSectionStatus) {
        YTKACEResumeExperiments();
        [self reload];
        YTKACEShowRestartNotice(self);
        return;
    }
    if (indexPath.section == YTKACEExperimentSectionChanged && indexPath.row == (NSInteger)self.changed.count) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:YTKACELocalized(@"Reset All")
                             message:YTKACELocalized(@"All flags go back to YouTube's values after a restart.")
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
        __weak __typeof__(self) weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Reset All") style:UIAlertActionStyleDestructive
                                                handler:^(__unused UIAlertAction *action) {
            YTKACEResetExperimentOverrides();
            YTKACEResumeExperiments();
            [weakSelf reload];
            if (weakSelf) YTKACEShowRestartNotice(weakSelf);
        }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    NSDictionary *flag = indexPath.section == YTKACEExperimentSectionChanged
        ? self.changed[(NSUInteger)indexPath.row] : self.shown[(NSUInteger)indexPath.row];
    if ([flag[@"locked"] boolValue]) {
        YTKACEShowNotice(YTKACELocalized(@"YTKACE uses this flag, so it can't be changed here."));
        return;
    }
    NSString *key = flag[@"key"];
    NSNumber *override = YTKACEExperimentOverrides()[key];
    NSNumber *youtube = [self youtubeValueFor:key];
    NSString *defaultTitle = youtube != nil
        ? [NSString stringWithFormat:@"%@ (%@)", YTKACELocalized(@"Default"), [self onOff:youtube]]
        : YTKACELocalized(@"Default");
    NSUInteger selected = override == nil ? 0 : (override.boolValue ? 1 : 2);
    __weak __typeof__(self) weakSelf = self;
    YTKACEPresentSelectionMenu(self, cell ?: self.view, flag[@"name"],
        @[defaultTitle, YTKACELocalized(@"On"), YTKACELocalized(@"Off")], selected, ^(NSUInteger index) {
            if (index == selected) return;
            YTKACESetExperimentOverride(key, index == 0 ? nil : @(index == 1));
            [weakSelf reload];
            if (weakSelf) YTKACEShowRestartNotice(weakSelf);
        });
}

@end
