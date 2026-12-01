#import "LEFavoriteHelper.h"
#import "TGStickerFetcher.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static NSString *LEExtractMD5(NSString *content) {
    if (![content isKindOfClass:[NSString class]] || !content.length) return nil;

    NSRegularExpression *regex =
        [NSRegularExpression regularExpressionWithPattern:@"md5=\"([^\"]+)\"" options:0 error:nil];
    NSTextCheckingResult *match = [regex firstMatchInString:content options:0 range:NSMakeRange(0, content.length)];
    if (match.numberOfRanges > 1) return [content substringWithRange:[match rangeAtIndex:1]];

    NSRange open = [content rangeOfString:@"<emoticonmd5>"];
    if (open.location != NSNotFound) {
        NSRange search = NSMakeRange(NSMaxRange(open), content.length - NSMaxRange(open));
        NSRange close = [content rangeOfString:@"</emoticonmd5>" options:0 range:search];
        if (close.location != NSNotFound) {
            return [content substringWithRange:NSMakeRange(NSMaxRange(open), close.location - NSMaxRange(open))];
        }
    }
    return nil;
}

static id LECallObjectArg(id target, SEL sel, id arg) {
    if (!target || ![target respondsToSelector:sel]) return nil;
    NSMethodSignature *sig = [target methodSignatureForSelector:sel];
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    [inv setTarget:target];
    [inv setSelector:sel];
    if (arg) [inv setArgument:&arg atIndex:2];
    [inv invoke];
    __unsafe_unretained id result = nil;
    [inv getReturnValue:&result];
    return result;
}

static UIViewController *LETopController(UIView *view) {
    UIResponder *responder = view;
    while (responder && ![responder isKindOfClass:[UIViewController class]]) responder = responder.nextResponder;
    UIViewController *vc = (UIViewController *)responder;
    if (!vc) vc = view.window.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

@implementation LEFavoriteHelper

+ (NSData *)dataForMD5:(NSString *)md5 sourcePath:(NSString **)sourcePath {
    NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject];
    NSArray *candidates = @[
        [NSString stringWithFormat:@"%@/WechatPrivate/wxamAutoClean/%@.wxam", library, md5],
        [NSString stringWithFormat:@"%@/WechatPrivate/wxamPIC/%@.wxam", library, md5],
        [NSString stringWithFormat:@"%@/WechatPrivate/emoticonAutoClean/%@.pic", library, md5],
        [NSString stringWithFormat:@"%@/WechatPrivate/emoticonPIC/%@.pic", library, md5],
    ];
    for (NSString *path in candidates) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (data.length) {
            if (sourcePath) *sourcePath = path;
            return data;
        }
    }
    return nil;
}

+ (void)favoriteCell:(id)cell {
    id viewModel = nil;
    @try { viewModel = [cell valueForKey:@"m_viewModel"]; } @catch (__unused NSException *e) {}
    id wrap = nil;
    @try { wrap = [viewModel valueForKey:@"m_messageWrap"]; } @catch (__unused NSException *e) {}
    NSString *content = nil;
    @try { content = [wrap valueForKey:@"m_nsContent"]; } @catch (__unused NSException *e) {}

    NSString *md5 = LEExtractMD5(content);
    if (!md5.length) {
        [self toast:@"无法获取表情信息" fromView:cell];
        return;
    }

    NSString *sourcePath = nil;
    NSData *data = [self dataForMD5:md5 sourcePath:&sourcePath];
    if (!data.length) {
        [self toast:@"表情文件不在缓存中" fromView:cell];
        return;
    }

    if ([sourcePath hasSuffix:@".wxam"]) {
        Class helper = NSClassFromString(@"RepeatHelper");
        SEL sel = NSSelectorFromString(@"convertWxamToGIF:");
        id converted = LECallObjectArg(helper, sel, data);
        if ([converted isKindOfClass:[NSData class]] && [converted length]) data = converted;
    }

    BOOL isGIF = data.length >= 3
        && ((const unsigned char *)data.bytes)[0] == 'G'
        && ((const unsigned char *)data.bytes)[1] == 'I'
        && ((const unsigned char *)data.bytes)[2] == 'F';
    NSString *ext = isGIF ? @"gif" : @"png";

    NSArray<NSString *> *categories = [TGStickerFetcher categories];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"收藏到分类"
                                                                   message:md5
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *name in categories) {
        [sheet addAction:[UIAlertAction actionWithTitle:name style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [self saveData:data md5:md5 ext:ext category:name fromView:cell];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"新建分类…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"新建分类"
                                                                       message:nil
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.placeholder = @"分类名"; }];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            NSString *name = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:
                              [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (!name.length) return;
            [self saveData:data md5:md5 ext:ext category:name fromView:cell];
        }]];
        [LETopController(cell) presentViewController:alert animated:YES completion:nil];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    UIViewController *host = LETopController(cell);
    sheet.popoverPresentationController.sourceView = cell;
    sheet.popoverPresentationController.sourceRect = [cell bounds];
    [host presentViewController:sheet animated:YES completion:nil];
}

+ (void)saveData:(NSData *)data
             md5:(NSString *)md5
             ext:(NSString *)ext
        category:(NSString *)category
        fromView:(UIView *)view {
    [TGStickerFetcher ensureCategory:category];
    NSString *dir = [TGStickerFetcher categoryDirectory:category];
    NSString *path = [dir stringByAppendingPathComponent:
                      [md5 stringByAppendingPathExtension:ext]];
    NSError *error = nil;
    BOOL ok = [data writeToFile:path options:NSDataWritingAtomic error:&error];
    if (!ok) {
        [self toast:@"收藏失败" fromView:view];
        return;
    }
    [[NSFileManager defaultManager] setAttributes:@{NSFileProtectionKey: NSFileProtectionNone,
                                                    NSFilePosixPermissions: @(0644)}
                                     ofItemAtPath:path error:nil];
    [[NSNotificationCenter defaultCenter] postNotificationName:@"LocalEmoji_FavoritesDidChange" object:nil];
    [self toast:[NSString stringWithFormat:@"✓ 已收藏到「%@」", category] fromView:view];
}

+ (void)toast:(NSString *)text fromView:(UIView *)view {
    if (!text.length) return;
    UIWindow *window = view.window ?: [UIApplication sharedApplication].keyWindow;
    if (!window) return;
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 220, 44)];
    label.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.82];
    label.textColor = [UIColor whiteColor];
    label.font = [UIFont systemFontOfSize:13.0];
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 0;
    label.layer.cornerRadius = 10.0;
    label.layer.masksToBounds = YES;
    label.text = text;
    CGFloat safeTop = window.safeAreaInsets.top;
    if (safeTop <= 0) safeTop = 44.0;
    label.frame = CGRectMake((window.bounds.size.width - 240.0) / 2.0, safeTop + 8.0, 240, 44);
    [window addSubview:label];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [label removeFromSuperview]; });
}

@end
