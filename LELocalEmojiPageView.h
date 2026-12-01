#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface LELocalEmojiPageView : UIView
@property (nonatomic, copy) NSString *currentCategory;
/// Optional send override. When nil, the WeChat emoticon sender is used.
@property (nonatomic, copy, nullable) void (^sendHandler)(NSString *path);
- (void)reloadForCurrentCategory;
- (void)reloadCategories;
@end

NS_ASSUME_NONNULL_END
