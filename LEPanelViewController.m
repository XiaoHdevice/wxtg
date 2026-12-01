#import "LEPanelViewController.h"

static const NSInteger kLEPanelViewTag = 0x4C45504E; // 'LEPN'

@interface LEPanelViewController ()
@property (nonatomic, strong) UIView *card;
@property (nonatomic, strong) UIView *dim;
@end

@implementation LEPanelViewController

+ (void)presentFrom:(UIViewController *)host {
    if (!host) return;
    UIViewController *top = host;
    while (top.presentedViewController) {
        if ([top.presentedViewController isKindOfClass:[LEPanelViewController class]]) return;
        top = top.presentedViewController;
    }
    LEPanelViewController *panel = [[LEPanelViewController alloc] init];
    panel.modalPresentationStyle = UIModalPresentationOverFullScreen;
    panel.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [top presentViewController:panel animated:YES completion:nil];
}

+ (void)dismiss {
    UIWindow *window = [UIApplication sharedApplication].keyWindow;
    UIViewController *host = window.rootViewController;
    while (host.presentedViewController) {
        if ([host.presentedViewController isKindOfClass:[LEPanelViewController class]]) {
            [host dismissViewControllerAnimated:YES completion:nil];
            return;
        }
        host = host.presentedViewController;
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.tag = kLEPanelViewTag;
    self.view.backgroundColor = [UIColor clearColor];

    _dim = [[UIView alloc] initWithFrame:self.view.bounds];
    _dim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.30];
    _dim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_dim addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(close)]];
    [self.view addSubview:_dim];

    CGFloat width = self.view.bounds.size.width - 20.0;
    CGFloat safeTop = self.view.safeAreaInsets.top;
    if (safeTop <= 0) safeTop = 44.0;
    CGFloat height = MIN(420.0, self.view.bounds.size.height * 0.52);
    height = MAX(height, 300.0);

    _card = [[UIView alloc] initWithFrame:CGRectMake(10.0, safeTop + 6.0, width, height)];
    _card.backgroundColor = [UIColor systemBackgroundColor];
    _card.layer.cornerRadius = 18.0;
    _card.layer.masksToBounds = NO;
    _card.layer.shadowColor = [UIColor blackColor].CGColor;
    _card.layer.shadowOpacity = 0.22;
    _card.layer.shadowRadius = 16.0;
    _card.layer.shadowOffset = CGSizeMake(0, 6);
    _card.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.view addSubview:_card];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16.0, 0, width - 100.0, 46.0)];
    title.text = @"本地表情";
    title.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold];
    title.textColor = [UIColor labelColor];
    title.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [_card addSubview:title];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(width - 54.0, 8.0, 46.0, 32.0);
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:14.0];
    close.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [close addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
    [_card addSubview:close];

    UIView *line = [[UIView alloc] initWithFrame:CGRectMake(0, 45.5, width, 0.5)];
    line.backgroundColor = [UIColor separatorColor];
    line.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [_card addSubview:line];

    _pageView = [[LELocalEmojiPageView alloc] initWithFrame:
                 CGRectMake(0, 46.0, width, height - 46.0)];
    _pageView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_card addSubview:_pageView];

    _card.frame = CGRectMake(10.0, safeTop + 6.0 - height, width, height);
    [UIView animateWithDuration:0.28
                          delay:0
         usingSpringWithDamping:0.9
          initialSpringVelocity:0.4
                        options:UIViewAnimationOptionCurveEaseOut
                     animations:^{
        self.card.frame = CGRectMake(10.0, safeTop + 6.0, width, height);
    } completion:nil];
}

- (void)close {
    [UIView animateWithDuration:0.2 animations:^{
        self.card.alpha = 0.0;
        self.dim.alpha = 0.0;
    } completion:^(BOOL finished) {
        [self dismissViewControllerAnimated:NO completion:nil];
    }];
}

@end
