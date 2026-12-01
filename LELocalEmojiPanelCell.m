#import "LELocalEmojiPanelCell.h"
#import "LELocalEmojiPageView.h"

@implementation LELocalEmojiPanelCell

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        _pageView = [[LELocalEmojiPageView alloc] initWithFrame:self.contentView.bounds];
        _pageView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self.contentView addSubview:_pageView];
    }
    return self;
}

@end
