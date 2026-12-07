// Remove Comment GIFs: hides the GIF attached to a comment or reply.
//
// The GIF is an Elements image node (id "id.comment_image_attachment-…") laid
// out with Yoga. Hiding it alone would leave its 128pt box, so its height and
// margins are set to zero as well and the comment closes up around it.
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"

NSString * const YTKACECommentGIFsHiddenKey = @"YTKACE.Preference.Overlay.CommentGIFsHidden";

// ASDimension and ASEdgeInsets from Texture.
typedef struct { NSInteger unit; CGFloat value; } YTKACEDimension;
typedef struct { YTKACEDimension top, left, bottom, right; } YTKACEDimensionInsets;
static const NSInteger YTKACEDimensionPoints = 1;

static IMP YTKACEOrigImageSetElement;

static void YTKACEImageSetElement(id self, SEL _cmd, id element) {
    ((void (*)(id, SEL, id))YTKACEOrigImageSetElement)(self, _cmd, element);
    if (!YTKACEFeatureEnabled(YTKACECommentGIFsHiddenKey)) return;
    SEL identifierSelector = @selector(accessibilityIdentifier);
    if (![self respondsToSelector:identifierSelector]) return;
    NSString *identifier = ((NSString *(*)(id, SEL))objc_msgSend)(self, identifierSelector);
    if (![identifier isKindOfClass:NSString.class] ||
        ![identifier hasPrefix:@"id.comment_image_attachment"]) return;
    SEL styleSelector = NSSelectorFromString(@"style");
    id style = [self respondsToSelector:styleSelector] ? ((id (*)(id, SEL))objc_msgSend)(self, styleSelector) : nil;
    SEL setHeight = NSSelectorFromString(@"setHeight:");
    SEL setWidth = NSSelectorFromString(@"setWidth:");
    SEL setMargin = NSSelectorFromString(@"setMargin:");
    YTKACEDimension zero = {YTKACEDimensionPoints, 0.0};
    if ([style respondsToSelector:setHeight]) {
        ((void (*)(id, SEL, YTKACEDimension))objc_msgSend)(style, setHeight, zero);
    }
    if ([style respondsToSelector:setWidth]) {
        ((void (*)(id, SEL, YTKACEDimension))objc_msgSend)(style, setWidth, zero);
    }
    if ([style respondsToSelector:setMargin]) {
        YTKACEDimensionInsets none = {zero, zero, zero, zero};
        ((void (*)(id, SEL, YTKACEDimensionInsets))objc_msgSend)(style, setMargin, none);
    }
    SEL setHidden = NSSelectorFromString(@"setHidden:");
    if ([self respondsToSelector:setHidden]) ((void (*)(id, SEL, BOOL))objc_msgSend)(self, setHidden, YES);
}

void YTKACEInstallCommentGIFHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class node = NSClassFromString(@"ELMImageNode");
        Method method = node == Nil ? NULL : class_getInstanceMethod(node, @selector(setElement:));
        // Only the shape this was written for: -(void)setElement:(id).
        if (method == NULL || strcmp(method_getTypeEncoding(method), "v24@0:8@16") != 0) return;
        YTKACEInstallInstanceHook(@"ELMImageNode", @"setElement:", (IMP)YTKACEImageSetElement,
                                  &YTKACEOrigImageSetElement);
    });
}
