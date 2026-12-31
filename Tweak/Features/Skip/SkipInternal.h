#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

void YTKACEBalnaSkipDidActivate(id controller, NSString *videoID, NSInteger generation);
void YTKACEBalnaSkipChannelResolved(id controller,
                                    NSString *videoID,
                                    NSInteger generation,
                                    NSString * _Nullable channelId,
                                    NSString * _Nullable handle,
                                    NSString * _Nullable channel,
                                    NSString * _Nullable title);
void YTKACEBalnaSkipTimeChanged(id controller, double time);

void YTKACERicsSkipDidActivate(id controller, NSString *videoID, NSInteger generation);
void YTKACERicsSkipChannelResolved(id controller,
                                   NSString *videoID,
                                   NSInteger generation,
                                   NSString * _Nullable channelId,
                                   NSString * _Nullable handle,
                                   NSString * _Nullable channel,
                                   NSString * _Nullable title);
void YTKACERicsSkipTimeChanged(id controller, double time);

NS_ASSUME_NONNULL_END
