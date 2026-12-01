#import "LESettingsSheet.h"
#import "TGStickerFetcher.h"

@interface LESettingsSheet () <UIGestureRecognizerDelegate>
@property (nonatomic, copy) void (^onBind)(void);
@property (nonatomic, copy) void (^onChange)(BOOL enabled);
@property (nonatomic, strong) UIView *card;
@property (nonatomic, strong) UILabel *hintLabel;
@property (nonatomic, strong) UISwitch *inboxSwitch;
@end

@implementation LESettingsSheet

+ (void)presentFrom:(UIViewController *)host
             onBind:(void (^)(void))onBind
           onChange:(void (^)(BOOL))onChange {
    if (!host) return;
    LESettingsSheet *sheet = [[LESettingsSheet alloc] init];
    sheet.onBind = onBind;
    sheet.onChange = onChange;
    sheet.modalPresentationStyle = UIModalPresentationOverFullScreen;
    sheet.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [host presentViewController:sheet animated:YES completion:nil];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.28];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                          action:@selector(close)];
    tap.delegate = self;
    [self.view addGestureRecognizer:tap];

    CGFloat width = MIN(300.0, self.view.bounds.size.width - 60.0);
    CGFloat height = 196.0;
    _card = [[UIView alloc] initWithFrame:CGRectMake((self.view.bounds.size.width - width) / 2.0,
                                                    (self.view.bounds.size.height - height) / 2.0,
                                                    width, height)];
    _card.backgroundColor = [UIColor secondarySystemBackgroundColor];
    _card.layer.cornerRadius = 14.0;
    _card.layer.masksToBounds = YES;
    _card.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
                             UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    [self.view addSubview:_card];

    // Title
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 12, width - 32, 20)];
    title.text = @"设置";
    title.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    title.textColor = [UIColor labelColor];
    [_card addSubview:title];

    UIView *line = [[UIView alloc] initWithFrame:CGRectMake(0, 38, width, 0.5)];
    line.backgroundColor = [UIColor separatorColor];
    [_card addSubview:line];

    // Row 1: bind bot
    UIButton *bind = [UIButton buttonWithType:UIButtonTypeSystem];
    bind.frame = CGRectMake(16, 46, width - 32, 26);
    bind.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    bind.titleLabel.font = [UIFont systemFontOfSize:13.0];
    [bind setTitle:@"绑定机器人" forState:UIControlStateNormal];
    [bind addTarget:self action:@selector(bindTapped) forControlEvents:UIControlEventTouchUpInside];
    [_card addSubview:bind];

    // Row 2: inbox switch
    UILabel *inboxTitle = [[UILabel alloc] initWithFrame:CGRectMake(16, 82, width - 80, 20)];
    inboxTitle.text = @"收件箱";
    inboxTitle.font = [UIFont systemFontOfSize:13.0];
    inboxTitle.textColor = [UIColor labelColor];
    [_card addSubview:inboxTitle];

    _inboxSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(width - 60, 78, 51, 31)];
    _inboxSwitch.transform = CGAffineTransformMakeScale(0.78, 0.78);
    _inboxSwitch.on = [TGStickerFetcher inboxEnabled];
    [_inboxSwitch addTarget:self action:@selector(inboxChanged) forControlEvents:UIControlEventValueChanged];
    [_card addSubview:_inboxSwitch];

    // Two-line hint, deliberately small.
    _hintLabel = [[UILabel alloc] initWithFrame:CGRectMake(16, 108, width - 32, 44)];
    _hintLabel.numberOfLines = 2;
    _hintLabel.font = [UIFont systemFontOfSize:10.0];
    _hintLabel.textColor = [UIColor secondaryLabelColor];
    _hintLabel.lineBreakMode = NSLineBreakByWordWrapping;
    [_card addSubview:_hintLabel];
    [self updateHint];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectMake(16, height - 40, width - 32, 30);
    close.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
    [close setTitle:@"完成" forState:UIControlStateNormal];
    close.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.12];
    close.layer.cornerRadius = 8.0;
    [close addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
    [_card addSubview:close];
}

- (void)updateHint {
    BOOL on = [TGStickerFetcher inboxEnabled];
    _hintLabel.text = on
        ? @"已开启，发给机器人即自动到插件。\n不需要时关闭即可。"
        : @"开启后发给机器人即自动到插件。\n不需要时关闭即可。";
    _hintLabel.textColor = on ? [UIColor systemGreenColor] : [UIColor secondaryLabelColor];
}

- (void)bindTapped {
    void (^handler)(void) = self.onBind;
    [self dismissViewControllerAnimated:NO completion:^{ if (handler) handler(); }];
}

- (void)inboxChanged {
    BOOL on = _inboxSwitch.on;
    [TGStickerFetcher setInboxEnabled:on];
    if (on) [TGStickerFetcher startInboxPolling];
    else [TGStickerFetcher stopInboxPolling];
    [self updateHint];
    if (self.onChange) self.onChange(on);
}

- (void)close {
    [self dismissViewControllerAnimated:YES completion:nil];
}

/// Only the dimmed background closes the sheet; taps on the card (switch,
/// buttons, hint) must not dismiss it.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    return ![touch.view isDescendantOfView:_card];
}

@end
