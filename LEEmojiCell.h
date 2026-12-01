#import <UIKit/UIKit.h>

@interface LEEmojiCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *imageView;

/// Assign a (possibly animated) image and make sure it actually plays.
/// UIImage from GIF data carries its frames in `images`; assigning it alone is
/// not always enough inside a host view hierarchy, so startAnimating is called
/// explicitly.
- (void)showImage:(UIImage *)image;
@end
