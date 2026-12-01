#import "WXEmoticonSender.h"
#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <objc/runtime.h>
#import <ImageIO/ImageIO.h>
#import "TGStickerVideoConverter.h"
#import "TGStickerLottieConverter.h"

static NSString *gCurrentChatId = nil;

static NSString *LECachedChatId(void) {
    return gCurrentChatId;
}

static void LECacheChatIdFromController(id vc) {
    @try {
        NSString *name = [vc valueForKeyPath:@"m_delegate.m_contact.m_nsUsrName"];
        if ([name isKindOfClass:[NSString class]] && name.length) {
            gCurrentChatId = [name copy];
        }
    } @catch (__unused NSException *e) {}
}

static void LEInstallChatHook(void) {
    static BOOL installed = NO;
    if (installed) return;
    Class cls = NSClassFromString(@"BaseMsgContentViewController");
    if (!cls) return;
    installed = YES;

    SEL sel = NSSelectorFromString(@"viewDidAppear:");
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return;
    IMP original = method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(^(id self, BOOL animated) {
        ((void (*)(id, SEL, BOOL))original)(self, sel, animated);
        LECacheChatIdFromController(self);
    }));
}

static NSData *LEConvertToGIFIfNeeded(NSData *data, NSString *ext) {
    if (![ext.lowercaseString isEqualToString:@"webp"]) return data;
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) return data;
    size_t count = CGImageSourceGetCount(src);
    if (count == 0) { CFRelease(src); return data; }

    NSMutableArray *frames = [NSMutableArray array];
    NSTimeInterval total = 0;
    size_t step = (count + 29) / 30;
    if (step < 1) step = 1;
    for (size_t i = 0; i < count; i += step) {
        CGImageRef cg = CGImageSourceCreateImageAtIndex(src, i, NULL);
        if (cg) {
            UIImage *img = [UIImage imageWithCGImage:cg];
            if (img) [frames addObject:img];
            CGImageRelease(cg);
        }
        double delay = 0.1;
        CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, i, NULL);
        if (props) {
            NSDictionary *dict = CFBridgingRelease(props);
            NSDictionary *gif = dict[(NSString *)kCGImagePropertyGIFDictionary];
            id value = gif[(NSString *)kCGImagePropertyGIFUnclampedDelayTime]
                       ?: gif[(NSString *)kCGImagePropertyGIFDelayTime];
            if (!value) {
                NSDictionary *webp = dict[@"{WebP}"];
                value = webp[@"UnclampedDelayTime"] ?: webp[@"DelayTime"];
            }
            if (value && [value doubleValue] > 0.01) delay = [value doubleValue];
        }
        total += delay;
    }
    CFRelease(src);
    if (!frames.count) return data;

    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)out,
                                                                  CFSTR("com.compuserve.gif"),
                                                                  frames.count, NULL);
    if (!dest) return data;
    CGImageDestinationSetProperties(dest, (__bridge CFDictionaryRef)@{
        (NSString *)kCGImagePropertyGIFDictionary: @{(NSString *)kCGImagePropertyGIFLoopCount: @0}
    });
    double perFrame = MAX(total / frames.count, 0.04);
    NSDictionary *frameProps = @{
        (NSString *)kCGImagePropertyGIFDictionary: @{
            (NSString *)kCGImagePropertyGIFDelayTime: @(perFrame),
            (NSString *)kCGImagePropertyGIFUnclampedDelayTime: @(perFrame)
        }
    };
    for (UIImage *image in frames) {
        if (!image.CGImage) continue;
        CGImageDestinationAddImage(dest, image.CGImage, (__bridge CFDictionaryRef)frameProps);
    }
    BOOL ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    return ok && out.length ? out : data;
}

static NSString *LEMD5Hex(NSData *data) {
    unsigned char digest[CC_MD5_DIGEST_LENGTH] = {0};
    CC_MD5(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:32];
    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

static NSString *LELibraryPath(void) {
    return [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject];
}

static id LECallObject(id target, SEL sel, id arg) {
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

@interface WXEmoticonSender ()
+ (id)serviceCenter;
+ (id)serviceNamed:(NSString *)className;
+ (NSString *)stringFromObject:(id)object keys:(NSArray<NSString *> *)keys;
@end

@implementation WXEmoticonSender

+ (nullable NSString *)currentChatId {
    NSString *cached = LECachedChatId();
    if (cached.length) return cached;

    Class base = NSClassFromString(@"BaseMsgContentViewController");
    if (!base) return nil;

    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        NSMutableArray *stack = [NSMutableArray array];
        if (window.rootViewController) [stack addObject:window.rootViewController];
        while (stack.count) {
            UIViewController *vc = stack.lastObject;
            [stack removeLastObject];
            if ([vc isKindOfClass:base]) {
                id name = nil;
                @try {
                    name = [vc valueForKeyPath:@"m_delegate.m_contact.m_nsUsrName"];
                } @catch (__unused NSException *e) {}
                if ([name isKindOfClass:[NSString class]] && [name length]) return name;
            }
            if (vc.presentedViewController) [stack addObject:vc.presentedViewController];
            [stack addObjectsFromArray:vc.childViewControllers];
        }
    }
    return nil;
}

+ (id)serviceCenter {
    Class cls = NSClassFromString(@"MMServiceCenter");
    if (!cls) return nil;
    SEL sel = NSSelectorFromString(@"defaultCenter");
    if (![cls respondsToSelector:sel]) return nil;
    IMP imp = [cls methodForSelector:sel];
    id (*fn)(id, SEL) = (id (*)(id, SEL))imp;
    return fn(cls, sel);
}

+ (id)serviceNamed:(NSString *)className {
    id center = [self serviceCenter];
    Class cls = NSClassFromString(className);
    SEL sel = NSSelectorFromString(@"getService:");
    if (!center || !cls || ![center respondsToSelector:sel]) return nil;
    return LECallObject(center, sel, cls);
}

+ (NSString *)stringFromObject:(id)object keys:(NSArray<NSString *> *)keys {
    for (NSString *key in keys) {
        @try {
            id value = [object valueForKey:key];
            if ([value isKindOfClass:[NSString class]] && [value length]) return value;
        } @catch (__unused NSException *e) {}
    }
    return nil;
}

+ (nullable NSString *)currentWxid {
    // 1. RepeatHelper (ZDY path)
    Class helper = NSClassFromString(@"RepeatHelper");
    SEL sel = NSSelectorFromString(@"getCurrentWxid");
    if (helper && [helper respondsToSelector:sel]) {
        IMP imp = [helper methodForSelector:sel];
        id (*fn)(id, SEL) = (id (*)(id, SEL))imp;
        id value = fn(helper, sel);
        if ([value isKindOfClass:[NSString class]] && [value length]) return value;
    }

    // 2. CContactMgr getSelf / getSelfContact
    NSArray *contactClasses = @[@"CContactMgr", @"ContactMgr"];
    NSArray *selfSelectors = @[@"getSelf", @"getSelfContact", @"getSelfContactInfo"];
    NSArray *nameKeys = @[@"m_nsUsrName", @"nsUsrName", @"usrName", @"wxid", @"m_nsUserName"];
    for (NSString *className in contactClasses) {
        id mgr = [self serviceNamed:className];
        if (!mgr) {
            Class cls = NSClassFromString(className);
            SEL def = NSSelectorFromString(@"defaultMgr");
            if (cls && [cls respondsToSelector:def]) {
                IMP imp = [cls methodForSelector:def];
                id (*fn)(id, SEL) = (id (*)(id, SEL))imp;
                mgr = fn(cls, def);
            }
        }
        if (!mgr) continue;
        for (NSString *selName in selfSelectors) {
            SEL candidate = NSSelectorFromString(selName);
            if (![mgr respondsToSelector:candidate]) continue;
            id contact = LECallObject(mgr, candidate, nil);
            NSString *name = [self stringFromObject:contact keys:nameKeys];
            if (name.length) return name;
        }
    }

    // 3. Account managers
    NSArray *accountClasses = @[@"WCAccountMgr", @"MMAccountMgr", @"WCAccountSwitchLogic", @"AccountMgr"];
    NSArray *accountSelectors = @[@"getCurrentUserName", @"currentUserName", @"getCurrentUserWxid",
                                  @"currentUserWxid", @"getUserName", @"getUserNameString"];
    for (NSString *className in accountClasses) {
        id mgr = [self serviceNamed:className];
        Class cls = NSClassFromString(className);
        if (!mgr && cls) {
            SEL shared = NSSelectorFromString(@"sharedInstance");
            if ([cls respondsToSelector:shared]) {
                IMP imp = [cls methodForSelector:shared];
                id (*fn)(id, SEL) = (id (*)(id, SEL))imp;
                mgr = fn(cls, shared);
            }
        }
        for (id target in (mgr ? @[mgr] : (cls ? @[cls] : @[]))) {
            for (NSString *selName in accountSelectors) {
                SEL candidate = NSSelectorFromString(selName);
                if (![target respondsToSelector:candidate]) continue;
                IMP imp = [target methodForSelector:candidate];
                id (*fn)(id, SEL) = (id (*)(id, SEL))imp;
                id value = fn(target, candidate);
                if ([value isKindOfClass:[NSString class]] && [value length]) return value;
            }
            NSString *name = [self stringFromObject:target keys:nameKeys];
            if (name.length) return name;
        }
    }

    // 4. BaseMsgContentViewController contact fallback (self contact is not here, but some builds expose it)
    Class base = NSClassFromString(@"BaseMsgContentViewController");
    if (base) {
        for (UIWindow *window in [UIApplication sharedApplication].windows) {
            NSMutableArray *stack = [NSMutableArray array];
            if (window.rootViewController) [stack addObject:window.rootViewController];
            while (stack.count) {
                UIViewController *vc = stack.lastObject;
                [stack removeLastObject];
                if ([vc isKindOfClass:base]) {
                    NSString *name = [self stringFromObject:vc
                                                       keys:@[@"m_delegate.m_contact.m_nsUsrName",
                                                              @"m_selfContact.m_nsUsrName"]];
                    if (name.length) return name;
                }
                if (vc.presentedViewController) [stack addObject:vc.presentedViewController];
                [stack addObjectsFromArray:vc.childViewControllers];
            }
        }
    }
    return nil;
}

+ (BOOL)isInChat {
    return [self currentChatId].length > 0;
}

+ (id)messageManager {
    Class contextClass = NSClassFromString(@"MMContext");
    if (!contextClass) return nil;
    SEL currentSel = NSSelectorFromString(@"currentContext");
    if (![contextClass respondsToSelector:currentSel]) return nil;
    IMP imp = [contextClass methodForSelector:currentSel];
    id (*fn)(id, SEL) = (id (*)(id, SEL))imp;
    id context = fn(contextClass, currentSel);
    Class managerClass = NSClassFromString(@"CMessageMgr");
    SEL getService = NSSelectorFromString(@"getService:");
    if (!context || !managerClass || ![context respondsToSelector:getService]) return nil;
    return LECallObject(context, getService, managerClass);
}

+ (BOOL)sendFileAtPath:(NSString *)path error:(NSError * _Nullable * _Nullable)error {
    LEInstallChatHook();
    NSData *data = [NSData dataWithContentsOfFile:path ?: @""];
    if (!data.length) {
        if (error) *error = [NSError errorWithDomain:@"WXEmoticonSender"
                                                code:-1
                                            userInfo:@{NSLocalizedDescriptionKey: @"文件为空"}];
        return NO;
    }

    NSString *to = [self currentChatId];
    if (!to.length) {
        if (error) *error = [NSError errorWithDomain:@"WXEmoticonSender"
                                                code:-2
                                            userInfo:@{NSLocalizedDescriptionKey: @"请先打开聊天窗口"}];
        return NO;
    }

    NSString *ext = path.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"webm"]) {
        NSData *gif = [TGStickerVideoConverter gifFromWebMData:data maxWidth:240 fps:16];
        if (!gif.length) {
            if (error) *error = [NSError errorWithDomain:@"WXEmoticonSender"
                                                    code:-8
                                                userInfo:@{NSLocalizedDescriptionKey: @"WebM 转 GIF 失败"}];
            return NO;
        }
        data = gif;
        ext = @"gif";
    } else if ([ext isEqualToString:@"tgs"]) {
        NSData *gif = [TGStickerLottieConverter gifFromTGSData:data maxWidth:240 fps:16];
        if (!gif.length) {
            if (error) *error = [NSError errorWithDomain:@"WXEmoticonSender"
                                                    code:-9
                                                userInfo:@{NSLocalizedDescriptionKey: @"TGS 转 GIF 失败"}];
            return NO;
        }
        data = gif;
        ext = @"gif";
    } else {
        data = LEConvertToGIFIfNeeded(data, ext);
        if ([ext isEqualToString:@"webp"]) ext = @"gif";
    }

    NSString *md5 = LEMD5Hex(data);
    NSString *picDir = [LELibraryPath() stringByAppendingPathComponent:@"WechatPrivate/emoticonPIC"];
    [[NSFileManager defaultManager] createDirectoryAtPath:picDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    NSString *picPath = [picDir stringByAppendingPathComponent:[md5 stringByAppendingPathExtension:@"pic"]];
    if (![[NSFileManager defaultManager] fileExistsAtPath:picPath]) {
        [data writeToFile:picPath atomically:YES];
    }

    id manager = [self messageManager];
    Class wrapClass = NSClassFromString(@"CEmoticonWrap");
    Class infoClass = NSClassFromString(@"EmojiInfoObj");
    Class emoticonMgr = NSClassFromString(@"CEmoticonMgr");
    if (!manager || !wrapClass || !infoClass || !emoticonMgr) {
        if (error) *error = [NSError errorWithDomain:@"WXEmoticonSender"
                                                code:-3
                                            userInfo:@{NSLocalizedDescriptionKey: @"微信表情类未找到"}];
        return NO;
    }

    id info = [[infoClass alloc] init];
    [info setValue:md5 forKey:@"md5"];

    id wrap = [[wrapClass alloc] init];
    [wrap setValue:@2 forKey:@"m_uiType"];
    [wrap setValue:info forKey:@"m_emojiInfo"];

    SEL genSel = NSSelectorFromString(@"genEmoticonMsgForEmoticonWrap:imageData:");
    if (![emoticonMgr respondsToSelector:genSel]) {
        if (error) *error = [NSError errorWithDomain:@"WXEmoticonSender"
                                                code:-4
                                            userInfo:@{NSLocalizedDescriptionKey: @"genEmoticonMsg 不可用"}];
        return NO;
    }

    NSMethodSignature *genSig = [emoticonMgr methodSignatureForSelector:genSel];
    NSInvocation *genInv = [NSInvocation invocationWithMethodSignature:genSig];
    [genInv setTarget:emoticonMgr];
    [genInv setSelector:genSel];
    [genInv setArgument:&wrap atIndex:2];
    [genInv setArgument:&data atIndex:3];
    [genInv invoke];

    __unsafe_unretained id message = nil;
    [genInv getReturnValue:&message];
    if (!message) {
        if (error) *error = [NSError errorWithDomain:@"WXEmoticonSender"
                                                code:-5
                                            userInfo:@{NSLocalizedDescriptionKey: @"生成消息失败"}];
        return NO;
    }

    NSString *from = [self currentWxid];
    if (from.length) {
        [message setValue:from forKey:@"m_nsFromUsr"];
    } else {
    }
    [message setValue:to forKey:@"m_nsToUsr"];
    [message setValue:@1 forKey:@"m_uiStatus"];

    SEL addSel = NSSelectorFromString(@"AddEmoticonMsg:MsgWrap:");
    if (![manager respondsToSelector:addSel]) {
        if (error) *error = [NSError errorWithDomain:@"WXEmoticonSender"
                                                code:-6
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                @"AddEmoticonMsg:MsgWrap: 不可用"}];
        return NO;
    }

    NSMethodSignature *addSig = [manager methodSignatureForSelector:addSel];
    if (!addSig) {
        if (error) *error = [NSError errorWithDomain:@"WXEmoticonSender"
                                                code:-6
                                            userInfo:@{NSLocalizedDescriptionKey: @"发送方法签名无效"}];
        return NO;
    }
    NSInvocation *addInv = [NSInvocation invocationWithMethodSignature:addSig];
    [addInv setTarget:manager];
    [addInv setSelector:addSel];
    [addInv setArgument:&to atIndex:2];
    [addInv setArgument:&message atIndex:3];
    [addInv invoke];

    return YES;
}


@end
