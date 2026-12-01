#import <UIKit/UIKit.h>
#import "LELocalEmojiPageView.h"

@interface LEPanelViewController : UIViewController
@property (nonatomic, strong) LELocalEmojiPageView *pageView;
+ (void)presentFrom:(UIViewController *)host;
+ (void)dismiss;
@end
