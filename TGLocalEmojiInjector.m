#import "TGLocalEmojiInjector.h"
#import "LELocalEmojiPageView.h"
#import "LEPanelViewController.h"
#import "TGStickerFetcher.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static const NSInteger kTGEntryTag = 0x54474C43; // 'TGLC'
static BOOL gScanning = NO;
static NSTimer *gTGScanTimer = nil;

static UILabel *TGFindLabel(UIView *root, NSString *text) {
    if ([root isKindOfClass:[UILabel class]] && [((UILabel *)root).text isEqualToString:text]) return (UILabel *)root;
    for (UIView *sub in root.subviews) {
        UILabel *found = TGFindLabel(sub, text);
        if (found) return found;
    }
    return nil;
}

static UIButton *TGFindButton(UIView *root, NSString *text) {
    if ([root isKindOfClass:[UIButton class]]) {
        UIButton *button = (UIButton *)root;
        NSString *title = [button titleForState:UIControlStateNormal];
        if ([title containsString:text]) return button;
    }
    for (UIView *sub in root.subviews) {
        UIButton *found = TGFindButton(sub, text);
        if (found) return found;
    }
    return nil;
}

static UIView *TGFindCommonAncestor(UIView *a, UIView *b) {
    NSMutableSet *ancestors = [NSMutableSet set];
    for (UIView *view = a; view; view = view.superview) [ancestors addObject:view];
    for (UIView *view = b; view; view = view.superview) {
        if ([ancestors containsObject:view]) return view;
    }
    return nil;
}

@implementation TGLocalEmojiInjector

+ (BOOL)isTelegram {
    static NSInteger cached = -1;
    if (cached < 0) {
        NSString *bundle = [[NSBundle mainBundle] bundleIdentifier];
        cached = [bundle isEqualToString:@"ph.telegra.Telegraph"] ? 1 : 0;
    }
    return cached == 1;
}

+ (void)install {
    static BOOL installed = NO;
    if (installed) return;
    installed = YES;

    // WeChat has no "全部 / 最近 / 收藏" row; scanning its huge view tree
    // every second only wasted CPU.
    if (![self isTelegram]) return;

    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        [self scanNow];
        [self retryScan];
    }];
    [[NSNotificationCenter defaultCenter] addObserverForName:UIWindowDidBecomeKeyNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        [self scanNow];
        [self retryScan];
    }];
    [self scanNow];
    [self retryScan];
    [self startWatching];
}

+ (void)startWatching {
    if (gTGScanTimer) return;
    // The host rebuilds the sticker panel row every time it is shown, which
    // used to drop our entry after the first open. A light 1s tick puts it
    // back, and costs nothing when the row is not on screen.
    gTGScanTimer = [NSTimer scheduledTimerWithTimeInterval:1.5
                                                   target:self
                                                 selector:@selector(watchTick:)
                                                 userInfo:nil
                                                  repeats:YES];
    gTGScanTimer.tolerance = 0.7;
}

+ (void)watchTick:(NSTimer *)timer {
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
    [self scanNow];
}

+ (void)retryScan {
    for (NSInteger i = 1; i <= 8; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [self scanNow]; });
    }
}

+ (void)scanNow {
    if (gScanning) return;
    gScanning = YES;
    @try {
        for (UIWindow *window in [UIApplication sharedApplication].windows) {
            if ([self injectIntoWindow:window]) break;
        }
    } @finally {
        gScanning = NO;
    }
}

+ (BOOL)injectIntoWindow:(UIWindow *)window {
    if (!window || window.hidden || window.alpha < 0.01) return NO;

    UILabel *allLabel = TGFindLabel(window, @"全部");
    UILabel *recentLabel = TGFindLabel(window, @"最近");
    UILabel *favLabel = TGFindLabel(window, @"收藏");
    UIButton *zipButton = nil;
    UIView *host = nil;
    UIView *row = nil;

    if (allLabel && recentLabel && favLabel) {
        host = TGFindCommonAncestor(allLabel, favLabel);
        host = TGFindCommonAncestor(host, recentLabel);
        if (!host) return NO;
        zipButton = TGFindButton(host, @"导入 ZIP") ?: TGFindButton(host, @"导入");
        row = zipButton ? TGFindCommonAncestor(zipButton, favLabel) : host;
    } else {
        // Some builds label the row differently. Fall back to the import
        // button, which is the only stable anchor in that toolbar.
        zipButton = TGFindButton(window, @"导入 ZIP") ?: TGFindButton(window, @"导入");
        if (!zipButton) return NO;
        row = zipButton.superview;
        host = row;
        favLabel = nil;
    }
    if (!row) row = host;
    if (!row) return NO;

    UIButton *existing = (UIButton *)[row viewWithTag:kTGEntryTag];
    if (existing && existing.window == window) return YES;

    // Drop stale copies from a previous panel instance.
    NSMutableArray *stack = [NSMutableArray arrayWithObject:window];
    while (stack.count) {
        UIView *view = stack.lastObject;
        [stack removeLastObject];
        if (view.tag == kTGEntryTag) [view removeFromSuperview];
        [stack addObjectsFromArray:view.subviews];
    }

    UIButton *entry = [UIButton buttonWithType:UIButtonTypeCustom];
    entry.tag = kTGEntryTag;
    entry.accessibilityLabel = @"本地表情";
    entry.translatesAutoresizingMaskIntoConstraints = NO;
    // Title + solid colour instead of a rendered background image: the host
    // sometimes re-tints images, which left a blank white pill.
    [entry setTitle:@"本地" forState:UIControlStateNormal];
    [entry setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    entry.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
    entry.titleLabel.adjustsFontSizeToFitWidth = YES;
    entry.backgroundColor = [UIColor colorWithRed:0.16 green:0.55 blue:0.92 alpha:1.0];
    entry.layer.cornerRadius = 15.0;
    entry.layer.masksToBounds = YES;
    [entry addTarget:self action:@selector(openPanel) forControlEvents:UIControlEventTouchUpInside];
    [row addSubview:entry];

    // Constraints instead of frames: the row is re-laid out whenever the
    // panel animates, and a fixed frame left the button off screen.
    if (favLabel) {
        [NSLayoutConstraint activateConstraints:@[
            [entry.widthAnchor constraintEqualToConstant:64.0],
            [entry.heightAnchor constraintEqualToConstant:30.0],
            [entry.centerYAnchor constraintEqualToAnchor:favLabel.centerYAnchor],
            [entry.leadingAnchor constraintEqualToAnchor:favLabel.trailingAnchor constant:10.0],
        ]];
    } else if (zipButton) {
        [NSLayoutConstraint activateConstraints:@[
            [entry.widthAnchor constraintEqualToConstant:64.0],
            [entry.heightAnchor constraintEqualToConstant:30.0],
            [entry.centerYAnchor constraintEqualToAnchor:zipButton.centerYAnchor],
            [entry.trailingAnchor constraintEqualToAnchor:zipButton.leadingAnchor constant:-10.0],
        ]];
    }

    BOOL hasLongPress = NO;
    for (UIGestureRecognizer *recognizer in host.gestureRecognizers) {
        if ([recognizer isKindOfClass:[UILongPressGestureRecognizer class]]) { hasLongPress = YES; break; }
    }
    if (!hasLongPress) {
        UILongPressGestureRecognizer *longPress =
            [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPress:)];
        longPress.minimumPressDuration = 0.6;
        longPress.cancelsTouchesInView = NO;
        [host addGestureRecognizer:longPress];
    }

    return YES;
}

+ (void)handleLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    [self openPanel];
}

+ (void)openPanel {
    UIWindow *window = [UIApplication sharedApplication].keyWindow;
    if (!window) return;
    UIViewController *host = window.rootViewController;
    while (host.presentedViewController) {
        if ([host.presentedViewController isKindOfClass:[LEPanelViewController class]]) return;
        host = host.presentedViewController;
    }
    [LEPanelViewController presentFrom:host];
}

+ (void)sendStickerAtPath:(NSString *)path {
    NSString *ext = path.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"tgs"] || [ext isEqualToString:@"webm"]) {
        [self toast:@"该格式需先转换（tools/tgs2gif.js 或 tgconvert_ios）"];
        return;
    }
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length) {
        [self toast:@"文件不存在"];
        return;
    }
    UIImage *image = [UIImage imageWithData:data];
    if (!image) {
        [self toast:@"无法读取图片"];
        return;
    }
    [UIPasteboard generalPasteboard].image = image;
    [self toast:@"已复制，可直接粘贴发送"];
}

+ (void)toast:(NSString *)text {
    UIWindow *window = [UIApplication sharedApplication].keyWindow;
    if (!window) return;
    // Small pill: the old 240×44 block sat over the sticker row.
    UIFont *font = [UIFont systemFontOfSize:11.0];
    NSDictionary *attrs = @{NSFontAttributeName: font};
    CGRect textRect = [text boundingRectWithSize:CGSizeMake(230.0, CGFLOAT_MAX)
                                         options:NSStringDrawingUsesLineFragmentOrigin
                                      attributes:attrs
                                         context:nil];
    CGFloat textWidth = MIN(MAX(ceil(textRect.size.width), 56.0), 230.0);
    CGFloat textHeight = MAX(ceil(textRect.size.height), 14.0);
    CGFloat width = textWidth + 20.0;
    CGFloat height = textHeight + 10.0;

    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, width, height)];
    label.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.78];
    label.textColor = [UIColor whiteColor];
    label.font = font;
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 2;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.layer.cornerRadius = height / 2.0;
    label.layer.masksToBounds = YES;
    label.text = text;
    CGFloat safeTop = window.safeAreaInsets.top;
    if (safeTop <= 0) safeTop = 44.0;
    label.frame = CGRectMake((window.bounds.size.width - width) / 2.0, safeTop + 4.0, width, height);
    label.tag = 0x54475453;
    [[window viewWithTag:0x54475453] removeFromSuperview];
    [window addSubview:label];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [label removeFromSuperview]; });
}

@end
