#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Small settings card shown from the "+" button: bind bot, and the inbox
/// switch with a two-line hint in a smaller font.
@interface LESettingsSheet : UIViewController

+ (void)presentFrom:(UIViewController *)host
             onBind:(void (^)(void))onBind
           onChange:(void (^)(BOOL enabled))onChange;

@end

NS_ASSUME_NONNULL_END
