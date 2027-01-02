#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../Downloads/DownloadLog.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>

// In Shorts, "2 replies >" opens a replies page on top of the comments. After
// going back, YouTube keeps loading "More replies" into that closed page, so
// they never show. Load them into the comments list that is open instead.

static IMP OriginalReplyLoaderInit;
static IMP OriginalListWillAppear;
static IMP OriginalListWillDisappear;

// YouTube makes the loader off the main thread, so what is open is noted here
// as pages come and go. Both tables are only used inside @synchronized.
static NSHashTable *YTKACEOpenLists;
static NSHashTable *YTKACEReplyLists;

static BOOL YTKACEListIsInside(UIViewController *list, NSString *className) {
    Class container = NSClassFromString(className);
    if (container == Nil) return NO;
    for (UIViewController *parent = list; parent != nil; parent = parent.parentViewController) {
        if ([parent isKindOfClass:container]) return YES;
    }
    return NO;
}

static void YTKACEListWillAppear(UIViewController *receiver, SEL selector, BOOL animated) {
    if (YTKACEListIsInside(receiver, @"YTEngagementPanelNavigationController")) {
        const BOOL replies = YTKACEListIsInside(receiver, @"YTCommentRepliesEngagementPanelContentViewController");
        @synchronized (YTKACEOpenLists) {
            [YTKACEOpenLists addObject:receiver];
            if (replies) [YTKACEReplyLists addObject:receiver];
        }
    }
    ((void (*)(id, SEL, BOOL))OriginalListWillAppear)(receiver, selector, animated);
}

static void YTKACEListWillDisappear(UIViewController *receiver, SEL selector, BOOL animated) {
    @synchronized (YTKACEOpenLists) {
        [YTKACEOpenLists removeObject:receiver];
    }
    ((void (*)(id, SEL, BOOL))OriginalListWillDisappear)(receiver, selector, animated);
}

static id YTKACEOpenListFor(id list) {
    @synchronized (YTKACEOpenLists) {
        if (list == nil || ![YTKACEReplyLists containsObject:list] || [YTKACEOpenLists containsObject:list]) return list;
        NSArray *open = YTKACEOpenLists.allObjects;
        YTKACEDebugLog(@"replies", @"closed page picked for replies, %lu open", (unsigned long)open.count);
        return open.count == 1 ? open.firstObject : list;
    }
}

static id YTKACEReplyLoaderInit(id receiver, SEL selector, id service, id continuationDelegate,
                                id mutationDelegate, id data) {
    return ((id (*)(id, SEL, id, id, id, id))OriginalReplyLoaderInit)(
        receiver, selector, service, YTKACEOpenListFor(continuationDelegate), YTKACEOpenListFor(mutationDelegate), data);
}

// Older YouTube versions open every thread as its own replies page. The page
// now comes with a mutationOperations switch, which those versions add to the
// page as if it were the list, so it stays empty. Keep the real list with the
// switch, and add that instead.
static IMP OriginalListSetup;
static const void *YTKACERealListsAssociation = &YTKACERealListsAssociation;

static id YTKACEReplyField(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

static void YTKACEListSetup(id receiver, SEL selector, id model, BOOL loadingMore, BOOL refreshing) {
    SEL hasOperations = NSSelectorFromString(@"hasMutationOperations");
    if ([model respondsToSelector:hasOperations] && ((BOOL (*)(id, SEL))objc_msgSend)(model, hasOperations)) {
        NSMutableArray *lists = [NSMutableArray array];
        for (id content in YTKACEReplyField(model, @"contentsArray")) {
            id list = YTKACEReplyField(content, @"itemSectionRenderer");
            if ([YTKACEReplyField(list, @"contentsArray") count] != 0) [lists addObject:list];
        }
        objc_setAssociatedObject(YTKACEReplyField(model, @"mutationOperations"), YTKACERealListsAssociation,
                                 lists, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    ((void (*)(id, SEL, id, BOOL, BOOL))OriginalListSetup)(receiver, selector, model, loadingMore, refreshing);
}

NSArray *YTKACEReplaceMisreadSections(NSArray *sections) {
    Class operations = NSClassFromString(@"YTISectionListMutationOperations");
    if (operations == Nil || sections.count != 1 || ![sections.firstObject isKindOfClass:operations]) return sections;
    NSArray *lists = objc_getAssociatedObject(sections.firstObject, YTKACERealListsAssociation);
    YTKACEDebugLog(@"replies", @"list switch added as a section, %lu real lists", (unsigned long)lists.count);
    return lists.count != 0 ? lists : sections;
}

void YTKACEInstallReplyLoadingHooks(void) {
    YTKACEInstallInstanceHook(@"YTSectionListViewController",
                              @"setupSectionListWithModel:isLoadingMore:isRefreshingFromContinuation:",
                              (IMP)YTKACEListSetup, &OriginalListSetup);
    YTKACEOpenLists = [NSHashTable weakObjectsHashTable];
    YTKACEReplyLists = [NSHashTable weakObjectsHashTable];
    if (!YTKACEInstallInstanceHook(@"YTSectionListViewController", @"viewWillAppear:",
                                   (IMP)YTKACEListWillAppear, &OriginalListWillAppear) ||
        !YTKACEInstallInstanceHook(@"YTSectionListViewController", @"viewWillDisappear:",
                                   (IMP)YTKACEListWillDisappear, &OriginalListWillDisappear)) return;
    YTKACEInstallInstanceHook(@"YTSectionListContinuationControllerBlock",
                              @"initWithService:continuationDelegate:mutationDelegate:initialContinuationData:",
                              (IMP)YTKACEReplyLoaderInit, &OriginalReplyLoaderInit);
}
