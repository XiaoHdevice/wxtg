#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Tiny pill toast in the top safe area. 11pt, one or two lines, auto width.
/// Used for both panel feedback and the "received a sticker" notice.
@interface LEToast : NSObject
+ (void)show:(NSString *)text;
+ (void)show:(NSString *)text duration:(NSTimeInterval)duration;

/// Persistent progress pill (imports). Reuses one label so updating the text
/// every file does not flicker, unlike calling show: repeatedly.
+ (void)showProgress:(NSString *)text;
+ (void)updateProgress:(NSString *)text;
+ (void)hideProgress;
@end

NS_ASSUME_NONNULL_END
