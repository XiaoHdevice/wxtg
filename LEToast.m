#import "LEToast.h"

static const NSInteger kLEToastTag = 0x4C45544F; // 'LETO'
static const NSInteger kLEProgressTag = 0x4C455047; // 'LEPG'

@implementation LEToast

+ (UILabel *)labelWithText:(NSString *)text tag:(NSInteger)tag {
    UIFont *font = [UIFont systemFontOfSize:11.0];
    NSDictionary *attrs = @{NSFontAttributeName: font};
    CGRect rect = [text boundingRectWithSize:CGSizeMake(230.0, CGFLOAT_MAX)
                                     options:NSStringDrawingUsesLineFragmentOrigin
                                  attributes:attrs
                                     context:nil];
    CGFloat textWidth = MIN(MAX(ceil(rect.size.width), 56.0), 230.0);
    CGFloat textHeight = MAX(ceil(rect.size.height), 14.0);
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
    label.tag = tag;
    label.userInteractionEnabled = NO;
    return label;
}

+ (void)place:(UILabel *)label inWindow:(UIWindow *)window {
    CGFloat safeTop = window.safeAreaInsets.top;
    if (safeTop <= 0) safeTop = 44.0;
    label.frame = CGRectMake((window.bounds.size.width - label.frame.size.width) / 2.0,
                             safeTop + 4.0,
                             label.frame.size.width, label.frame.size.height);
}

+ (void)showProgress:(NSString *)text {
    if (!text.length) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = [UIApplication sharedApplication].keyWindow;
        if (!window) return;
        UILabel *label = (UILabel *)[window viewWithTag:kLEProgressTag];
        if (label) {
            [self updateProgress:text];
            return;
        }
        // The one-shot toast would otherwise sit on top of the progress pill.
        [[window viewWithTag:kLEToastTag] removeFromSuperview];
        label = [self labelWithText:text tag:kLEProgressTag];
        [self place:label inWindow:window];
        [window addSubview:label];
    });
}

+ (void)updateProgress:(NSString *)text {
    if (!text.length) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = [UIApplication sharedApplication].keyWindow;
        UILabel *old = (UILabel *)[window viewWithTag:kLEProgressTag];
        if (!old) {
            [self showProgress:text];
            return;
        }
        // Re-measure: the text width changes as the counter grows.
        UILabel *fresh = [self labelWithText:text tag:kLEProgressTag];
        [self place:fresh inWindow:window];
        [window addSubview:fresh];
        [old removeFromSuperview];
    });
}

+ (void)hideProgress {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = [UIApplication sharedApplication].keyWindow;
        [[window viewWithTag:kLEProgressTag] removeFromSuperview];
    });
}

+ (void)show:(NSString *)text {
    [self show:text duration:1.6];
}

+ (void)show:(NSString *)text duration:(NSTimeInterval)duration {
    if (!text.length) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = [UIApplication sharedApplication].keyWindow;
        if (!window) return;

        [[window viewWithTag:kLEToastTag] removeFromSuperview];

        UILabel *label = [self labelWithText:text tag:kLEToastTag];
        [self place:label inWindow:window];
        label.alpha = 0.0;
        [window addSubview:label];
        [UIView animateWithDuration:0.15 animations:^{ label.alpha = 1.0; }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(duration * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [UIView animateWithDuration:0.2 animations:^{ label.alpha = 0.0; }
                             completion:^(BOOL finished) { [label removeFromSuperview]; }];
        });
    });
}

@end
