#import "LEEmojiCell.h"

@implementation LEEmojiCell

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
        self.layer.cornerRadius = 6.0;
        self.layer.masksToBounds = YES;

        _imageView = [[UIImageView alloc] initWithFrame:self.contentView.bounds];
        _imageView.contentMode = UIViewContentModeScaleAspectFit;
        _imageView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self.contentView addSubview:_imageView];
    }
    return self;
}

- (void)prepareForReuse {
    [super prepareForReuse];
    [self.imageView stopAnimating];
    self.imageView.animationImages = nil;
    self.imageView.image = nil;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    // startAnimating on a cell that is not yet in a window is a no-op on iOS:
    // the animation simply never begins, which is why the grid looked frozen
    // even though the file was an animated GIF. Restart once attached.
    if (self.window && self.imageView.animationImages.count >= 2 &&
        !self.imageView.isAnimating) {
        [self.imageView startAnimating];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    // The host re-lays the cell out after we set the frames; some builds stop
    // the animation at that point.
    if (self.window && self.imageView.animationImages.count >= 2 &&
        !self.imageView.isAnimating) {
        [self.imageView startAnimating];
    }
}

- (void)showImage:(UIImage *)image {
    NSArray<UIImage *> *frames = image.images;
    if (frames.count >= 2) {
        // Drive the frames through UIImageView's own animation machinery.
        // Assigning an animated UIImage to .image works in plain UIKit but not
        // reliably inside WeChat's panel, which is why the grid looked frozen.
        self.imageView.image = frames.firstObject;
        self.imageView.animationImages = frames;
        self.imageView.animationDuration = MAX(image.duration, 0.1);
        self.imageView.animationRepeatCount = 0;
        [self.imageView startAnimating];
        return;
    }
    [self.imageView stopAnimating];
    self.imageView.animationImages = nil;
    self.imageView.image = image;
}

@end
