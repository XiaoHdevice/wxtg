#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface WXEmoticonSender : NSObject
+ (BOOL)sendFileAtPath:(NSString *)path error:(NSError * _Nullable * _Nullable)error;
+ (nullable NSString *)currentChatId;
+ (nullable NSString *)currentWxid;
+ (BOOL)isInChat;
@end

NS_ASSUME_NONNULL_END
