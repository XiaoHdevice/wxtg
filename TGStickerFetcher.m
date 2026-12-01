//
//  TGStickerFetcher.m
//

#import "TGStickerFetcher.h"
#import "TGStickerVideoConverter.h"
#import "TGStickerLottieConverter.h"
#import "LEToast.h"

#import <CommonCrypto/CommonDigest.h>
#import <ImageIO/ImageIO.h>
#import <UIKit/UIKit.h>

NSString * const TGStickerErrorDomain = @"TGStickerErrorDomain";

static NSString * const kTGBotTokenKey       = @"com.custom.localemoji.telegramBotToken";
static NSString * const kTGAPIBaseKey        = @"com.custom.localemoji.apiBase";
static NSString * const kTGDirectAPIBase     = @"https://api.telegram.org";
static NSString * const kTGCategoriesKey     = @"com.custom.localemoji.categories";
static NSString * const kTGCategoryPacksKey  = @"com.custom.localemoji.categoryPacks";
static NSString * const kTGInboxEnabledKey   = @"com.custom.localemoji.inboxEnabled";
static NSString * const kTGInboxOffsetKey    = @"com.custom.localemoji.inboxOffset";
static NSString * const kTGInboxOwnerKey     = @"com.custom.localemoji.inboxOwner";
static NSString * const kTGDefaultCategory   = @"默认";
static NSString * const kTGFallbackCategory  = @"TG贴纸";
static NSString * const kTGFavoritesCategory = @"我的收藏";
static NSString * const kTGInboxCategoryName = @"TG收件箱";

/// The Bot API call and the file transfer are latency bound, so a handful of
/// parallel workers is what turns a minute-long import into seconds. Full mode
/// does FFmpeg/rlottie work per sticker and keeps fewer workers so the UI
/// stays responsive.
static NSInteger TGImportConcurrency(TGStickerImportMode mode) {
    return (mode == TGStickerImportModeFast) ? 6 : 3;
}

#pragma mark - Small helpers

static NSError *TGError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:TGStickerErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"未知错误"}];
}

static NSString *TGMD5Hex(NSData *data) {
    unsigned char digest[CC_MD5_DIGEST_LENGTH] = {0};
    CC_MD5(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_MD5_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

static NSString *TGTrim(NSString *s) {
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSString *TGSanitizeCategory(NSString *raw) {
    if (!raw.length) return nil;
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/\\:?%*|\"<>\n\r\t"];
    NSString *s = [[raw componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@""];
    s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (s.length > 40) s = [s substringToIndex:40];
    if (!s.length) return nil;
    if ([s isEqualToString:@"thumbs"]) return nil;
    if ([s hasSuffix:@"缩略图"]) return nil;
    return s;
}

static NSData *TGHTTPGetTimeout(NSString *urlString, NSTimeInterval timeout, NSError **outError) {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        if (outError) *outError = TGError(-1, @"URL 无效");
        return nil;
    }

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *result = nil;
    __block NSError *resultError = nil;

    NSURLRequest *req = [NSURLRequest requestWithURL:url
                                         cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                     timeoutInterval:timeout];
    NSURLSessionDataTask *task = [[NSURLSession sharedSession]
        dataTaskWithRequest:req
          completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            result = data;
            resultError = error;
            if (!error && [response isKindOfClass:[NSHTTPURLResponse class]]) {
                NSInteger code = ((NSHTTPURLResponse *)response).statusCode;
                if (code >= 400) {
                    resultError = TGError(code, [NSString stringWithFormat:@"HTTP %ld", (long)code]);
                }
            }
            dispatch_semaphore_signal(sem);
        }];
    [task resume];

    long timedOut = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW,
                                                              (int64_t)(timeout * NSEC_PER_SEC)));
    if (timedOut != 0) {
        if (outError) *outError = TGError(-2, @"请求超时");
        return nil;
    }
    if (outError) *outError = resultError;
    return resultError ? nil : result;
}

static NSData *TGHTTPGet(NSString *urlString, NSError **outError) __attribute__((unused));
static NSData *TGHTTPGet(NSString *urlString, NSError **outError) {
    return TGHTTPGetTimeout(urlString, 60.0, outError);
}

/// One retry. Telegram occasionally answers 429/5xx under parallel load; a
/// single retry keeps a big pack from losing stickers without slowing the
/// happy path.
static NSData *TGHTTPGetRetry(NSString *urlString, NSError **outError) {
    NSError *error = nil;
    NSData *data = TGHTTPGetTimeout(urlString, 25.0, &error);
    if (data.length) return data;
    NSInteger code = error.code;
    if (code == -2 || code == 429 || (code >= 500 && code < 600)) {
        [NSThread sleepForTimeInterval:0.6];
        return TGHTTPGetTimeout(urlString, 25.0, outError);
    }
    if (outError) *outError = error;
    return nil;
}

/// No retry, custom timeout: used for long polling, where the request is
/// supposed to sit open and a retry would double the wait.
static NSData *TGHTTPGetLongPoll(NSString *urlString, NSTimeInterval timeout, NSError **outError) {
    return TGHTTPGetTimeout(urlString, timeout, outError);
}

static NSDictionary *TGJSONObject(NSData *data, NSError **outError) {
    if (!data.length) {
        if (outError) *outError = TGError(-3, @"服务器返回空数据");
        return nil;
    }
    NSError *jsonError = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError];
    if (![obj isKindOfClass:[NSDictionary class]]) {
        if (outError) *outError = jsonError ?: TGError(-4, @"JSON 解析失败");
        return nil;
    }
    return (NSDictionary *)obj;
}

static void TGReport(TGStickerProgress progress, NSInteger done, NSInteger total, NSString *message) {
    if (!progress) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        progress(done, total, message ?: @"");
    });
}

/// Streamed to the panel so stickers appear one by one while the pack is still
/// downloading, instead of all at once when the whole import finishes.
static void TGPostImport(NSString *category, NSString *path, BOOL animated) {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    if (category.length) info[@"category"] = category;
    if (path.length) info[@"path"] = path;
    info[@"animated"] = @(animated);
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:@"LocalEmoji_ImportProgress"
                                                            object:nil
                                                          userInfo:info];
    });
}

/// Announced once per pack, so an open panel can jump to the new category.
static void TGPostImportStarted(NSString *category, NSInteger total) {
    if (!category.length) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:@"LocalEmoji_ImportStarted"
                                                            object:nil
                                                          userInfo:@{@"category": category,
                                                                     @"total": @(total)}];
    });
}

/// A still preview has been replaced by the real animated GIF.
static void TGPostStickerUpgraded(NSString *category, NSString *path) {
    if (!path.length) return;
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    if (category.length) info[@"category"] = category;
    info[@"path"] = path;
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:@"LocalEmoji_StickerUpgraded"
                                                            object:nil
                                                          userInfo:info];
    });
}

static void TGFinish(TGStickerCompletion completion,
                     NSDictionary *info,
                     NSArray<NSString *> *paths,
                     NSError *error) {
    if (!completion) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completion(info, paths, error);
    });
}

#pragma mark - Image helpers

static NSDictionary *TGFrameDelayProperties(CGImageSourceRef src, size_t index) {
    CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, index, NULL);
    if (!props) return nil;
    NSDictionary *dict = CFBridgingRelease(props);
    NSDictionary *gif = dict[(NSString *)kCGImagePropertyGIFDictionary];
    id delay = gif[(NSString *)kCGImagePropertyGIFUnclampedDelayTime];
    if (!delay) delay = gif[(NSString *)kCGImagePropertyGIFDelayTime];
    if (!delay) {
        NSDictionary *webp = dict[@"{WebP}"];
        delay = webp[@"UnclampedDelayTime"] ?: webp[@"DelayTime"];
    }
    if (!delay) return nil;
    double value = [delay doubleValue];
    if (value <= 0.01) return nil;
    return @{@"delay": @(value)};
}

static NSData *TGEncodeGIF(NSArray<UIImage *> *frames, NSTimeInterval totalDuration) {
    if (!frames.count) return nil;
    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)out,
                                                                  CFSTR("com.compuserve.gif"),
                                                                  frames.count, NULL);
    if (!dest) return nil;

    NSDictionary *fileProps = @{
        (NSString *)kCGImagePropertyGIFDictionary: @{
            (NSString *)kCGImagePropertyGIFLoopCount: @0
        }
    };
    CGImageDestinationSetProperties(dest, (__bridge CFDictionaryRef)fileProps);

    NSTimeInterval perFrame = totalDuration > 0 ? totalDuration / frames.count : 0.1;
    perFrame = MAX(perFrame, 0.04);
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
    return ok ? out : nil;
}

/// WebP -> GIF. Static WebP becomes a one-frame GIF, because WeChat's
/// emoticon sender only accepts GIF/PNG/JPEG payloads.
static NSData *TGConvertWebPToGIF(NSData *data, CGFloat maxPixel, size_t maxFrames) {
    if (data.length < 16) return nil;
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) return nil;
    size_t count = CGImageSourceGetCount(src);
    if (count == 0) {
        CFRelease(src);
        return nil;
    }

    if (maxFrames < 1) maxFrames = 30;
    size_t step = (count + maxFrames - 1) / maxFrames;
    if (step < 1) step = 1;

    NSMutableArray<UIImage *> *frames = [NSMutableArray array];
    NSTimeInterval total = 0;
    CGFloat target = MAX(maxPixel, 64.0);
    for (size_t i = 0; i < count; i += step) {
        // Decode the actual frame, then downscale it. Using
        // CGImageSourceCreateThumbnailAtIndex here returned only the first
        // frame, which is why imported WebP stickers stopped animating.
        CGImageRef cg = CGImageSourceCreateImageAtIndex(src, i, NULL);
        if (cg) {
            size_t w = CGImageGetWidth(cg);
            size_t h = CGImageGetHeight(cg);
            if (w > target) {
                size_t nw = (size_t)target;
                size_t nh = (size_t)lround((double)h * (double)nw / (double)w);
                if (nh < 1) nh = 1;
                CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                CGContextRef ctx = CGBitmapContextCreate(NULL, nw, nh, 8, 0, cs,
                                                         kCGImageAlphaPremultipliedLast);
                CGColorSpaceRelease(cs);
                if (ctx) {
                    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
                    CGContextDrawImage(ctx, CGRectMake(0, 0, nw, nh), cg);
                    CGImageRef scaled = CGBitmapContextCreateImage(ctx);
                    CGContextRelease(ctx);
                    if (scaled) {
                        UIImage *img = [UIImage imageWithCGImage:scaled];
                        if (img) [frames addObject:img];
                        CGImageRelease(scaled);
                    }
                }
            } else {
                UIImage *img = [UIImage imageWithCGImage:cg];
                if (img) [frames addObject:img];
            }
            CGImageRelease(cg);
        }
        NSDictionary *delay = TGFrameDelayProperties(src, i);
        total += delay ? [delay[@"delay"] doubleValue] : 0.1;
    }
    CFRelease(src);

    if (frames.count == 0) return nil;
    if (total <= 0) total = frames.count * 0.1;
    return TGEncodeGIF(frames, total);
}

static NSData *TGJPEGThumbnailData(NSData *data, CGFloat maxPixel) {
    if (!data.length) return nil;
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) {
        UIImage *image = [UIImage imageWithData:data];
        return image ? UIImageJPEGRepresentation(image, 0.85) : nil;
    }
    NSDictionary *opts = @{
        (NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (NSString *)kCGImageSourceThumbnailMaxPixelSize: @(maxPixel)
    };
    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
    CFRelease(src);
    if (!cg) return nil;
    UIImage *image = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return image ? UIImageJPEGRepresentation(image, 0.85) : nil;
}

static NSData *TGGIFThumbnailData(NSData *data, CGFloat maxPixel) {
    if (!data.length) return nil;
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) return nil;
    NSDictionary *opts = @{
        (NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (NSString *)kCGImageSourceThumbnailMaxPixelSize: @(maxPixel)
    };
    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
    CFRelease(src);
    if (!cg) return nil;
    UIImage *image = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    if (!image) return nil;
    return TGEncodeGIF(@[image], 0.1);
}

#pragma mark - Fetcher

@implementation TGStickerFetcher

+ (NSString *)defaultBotToken {
    NSString *stored = [[NSUserDefaults standardUserDefaults] stringForKey:kTGBotTokenKey];
    return TGTrim(stored ?: @"");
}

+ (void)setDefaultBotToken:(NSString *)token {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *trimmed = TGTrim(token ?: @"");
    if (trimmed.length) {
        [defaults setObject:trimmed forKey:kTGBotTokenKey];
    } else {
        [defaults removeObjectForKey:kTGBotTokenKey];
    }
    [defaults synchronize];
    // Re-probe the configured service when credentials change.
    [self resetResolvedBase];
    [self resetInboxOwner];
    [self stopInboxPolling];
    [self startInboxPolling];
}

+ (BOOL)hasCustomBotToken {
    return [self defaultBotToken].length > 0;
}

static NSString *TGHTTPSAPIBase(NSString *value) {
    NSString *clean = TGTrim(value ?: @"");
    NSURLComponents *url = [NSURLComponents componentsWithString:clean];
    if (![url.scheme.lowercaseString isEqualToString:@"https"] || !url.host.length ||
        url.user || url.password || url.query || url.fragment ||
        (url.path.length && ![url.path isEqualToString:@"/"])) return nil;
    url.path = @"";
    return url.string;
}

+ (NSString *)apiBase {
    NSString *stored = [[NSUserDefaults standardUserDefaults] stringForKey:kTGAPIBaseKey];
    return TGHTTPSAPIBase(stored) ?: kTGDirectAPIBase;
}

+ (void)setApiBase:(NSString *)base {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *clean = TGHTTPSAPIBase(base);
    if (clean.length) [defaults setObject:clean forKey:kTGAPIBaseKey];
    else [defaults removeObjectForKey:kTGAPIBaseKey];
    [defaults synchronize];
    [self resetResolvedBase];
}

+ (NSArray<NSString *> *)baseCandidates {
    return @[[self apiBase]];
}

/// The winner of the last probe. Requests use it directly so a dead proxy does
/// not cost 15s on every call.
static NSString *gResolvedBase = nil;

+ (void)resetResolvedBase {
    @synchronized (self) { gResolvedBase = nil; }
}

/// Base used for ordinary requests: the probed winner, else the configured
/// one. A failed probe is retried lazily so the app recovers on its own when
/// the network comes back.
+ (NSString *)requestBase {
    @synchronized (self) {
        if (gResolvedBase.length) return gResolvedBase;
    }
    return [self apiBase];
}

+ (void)probeConnectivityWithCompletion:(void (^)(NSString *, NSError *))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *token = [self defaultBotToken];
        NSError *lastError = nil;
        for (NSString *base in [self baseCandidates]) {
            NSError *error = nil;
            NSDictionary *json = [self callBotMethod:@"getMe"
                                               token:token
                                              params:nil
                                                base:base
                                               retry:NO
                                             timeout:10.0
                                               error:&error];
            NSString *username = json[@"result"][@"username"];
            if ([username isKindOfClass:[NSString class]] && username.length) {
                @synchronized (self) { gResolvedBase = base; }
                if (completion) {
                    dispatch_async(dispatch_get_main_queue(), ^{ completion(base, nil); });
                }
                return;
            }
            lastError = error ?: TGError(-31, @"getMe 返回异常");
        }
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, lastError); });
        }
    });
}

/// Same probe, but blocks. Used inside the poll loop where a worker thread is
/// already dedicated to this.
+ (NSString *)probeConnectivityBlocking {
    NSString *token = [self defaultBotToken];
    for (NSString *base in [self baseCandidates]) {
        NSDictionary *json = [self callBotMethod:@"getMe"
                                           token:token
                                          params:nil
                                            base:base
                                           retry:NO
                                         timeout:8.0
                                           error:nil];
        NSString *username = json[@"result"][@"username"];
        if ([username isKindOfClass:[NSString class]] && username.length) {
            @synchronized (self) { gResolvedBase = base; }
            return base;
        }
    }
    return nil;
}

+ (void)checkProxy:(NSString *)base
             token:(NSString *)token
        completion:(void (^)(NSString *, NSError *))completion {
    void (^finish)(NSString *, NSError *) = ^(NSString *username, NSError *error) {
        if (!completion) return;
        dispatch_async(dispatch_get_main_queue(), ^{ completion(username, error); });
    };
    NSString *clean = TGHTTPSAPIBase(base);
    NSString *botToken = TGTrim(token ?: @"");
    if (!clean.length) {
        finish(nil, TGError(-40, @"代理地址须为 HTTPS 域名"));
        return;
    }
    if (!botToken.length) {
        finish(nil, TGError(-11, @"Token 为空"));
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *error = nil;
        NSDictionary *json = [self callBotMethod:@"getMe"
                                           token:botToken
                                          params:nil
                                            base:clean
                                           retry:NO
                                         timeout:15.0
                                           error:&error];
        NSString *username = json[@"result"][@"username"];
        if (![username isKindOfClass:[NSString class]] || !username.length) {
            finish(nil, error ?: TGError(-31, @"getMe 返回异常"));
            return;
        }
        finish(username, nil);
    });
}

+ (TGStickerImportMode)importMode {
    // Always fast first, animate later: the pack shows up in seconds and the
    // video stickers are upgraded in the background. There is no UI to switch
    // to the old blocking behaviour any more.
    return TGStickerImportModeFast;
}

+ (void)setImportMode:(TGStickerImportMode)mode {
    (void)mode;   // kept for source compatibility; fast is the only mode
}

+ (void)validateToken:(NSString *)token
           completion:(void (^)(NSString *, NSError *))completion {
    NSString *trimmed = TGTrim(token ?: @"");
    void (^finish)(NSString *, NSError *) = ^(NSString *username, NSError *error) {
        if (!completion) return;
        dispatch_async(dispatch_get_main_queue(), ^{ completion(username, error); });
    };
    if (!trimmed.length) {
        finish(nil, TGError(-30, @"Token 为空"));
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *error = nil;
        NSDictionary *json = [self callBotMethod:@"getMe" token:trimmed params:nil error:&error];
        NSDictionary *result = json[@"result"];
        NSString *username = [result isKindOfClass:[NSDictionary class]] ? result[@"username"] : nil;
        if (![username isKindOfClass:[NSString class]] || !username.length) username = nil;
        finish(username, error ?: (username ? nil : TGError(-31, @"getMe 返回异常")));
    });
}

+ (NSString *)normalizePackName:(NSString *)input {
    NSString *s = TGTrim(input ?: @"");
    if (!s.length) return nil;

    for (NSString *marker in @[@"addstickers/", @"stickers/"]) {
        NSRange r = [s rangeOfString:marker options:NSCaseInsensitiveSearch];
        if (r.location != NSNotFound) {
            s = [s substringFromIndex:NSMaxRange(r)];
            NSRange cut = [s rangeOfCharacterFromSet:
                           [NSCharacterSet characterSetWithCharactersInString:@"?#/&"]];
            if (cut.location != NSNotFound) s = [s substringToIndex:cut.location];
            s = TGTrim(s);
            return s.length ? s : nil;
        }
    }

    // tg://addstickers?set=NAME  /  ...?set=NAME
    NSRange setRange = [s rangeOfString:@"set=" options:NSCaseInsensitiveSearch];
    if (setRange.location != NSNotFound) {
        NSString *value = [s substringFromIndex:NSMaxRange(setRange)];
        NSRange cut = [value rangeOfCharacterFromSet:
                       [NSCharacterSet characterSetWithCharactersInString:@"&#/"]];
        if (cut.location != NSNotFound) value = [value substringToIndex:cut.location];
        value = TGTrim(value);
        return value.length ? value : nil;
    }

    if ([s rangeOfString:@"/"].location != NSNotFound ||
        [s rangeOfString:@"."].location != NSNotFound) {
        return nil;   // looks like an unsupported URL
    }
    return TGSanitizeCategory(s);
}

+ (NSString *)localFavoritesRoot {
    NSString *library = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject];
    NSString *root = [[library stringByAppendingPathComponent:@"Preferences"]
                              stringByAppendingPathComponent:@"MemePlugin/local_favorites"];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:root]) {
        [fm createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:nil];
        [fm setAttributes:@{NSFileProtectionKey: NSFileProtectionNone,
                            NSFilePosixPermissions: @(0755)}
             ofItemAtPath:root error:nil];
    }
    return root;
}

+ (NSString *)categoryDirectory:(NSString *)category {
    NSString *name = category.length ? category : kTGDefaultCategory;
    if ([name isEqualToString:@"default"]) name = kTGDefaultCategory;
    NSString *dir = [[self localFavoritesRoot] stringByAppendingPathComponent:name];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:dir]) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        [fm setAttributes:@{NSFileProtectionKey: NSFileProtectionNone,
                            NSFilePosixPermissions: @(0755)}
             ofItemAtPath:dir error:nil];
    }
    return dir;
}

+ (NSString *)thumbnailDirectory:(NSString *)category {
    NSString *name = category.length ? category : kTGDefaultCategory;
    NSString *dir = [[self categoryDirectory:name]
                        stringByAppendingPathComponent:[NSString stringWithFormat:@"%@缩略图", name]];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:dir]) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        [fm setAttributes:@{NSFileProtectionKey: NSFileProtectionNone,
                            NSFilePosixPermissions: @(0755)}
             ofItemAtPath:dir error:nil];
    }
    return dir;
}

+ (NSData *)downloadFile:(NSString *)filePath token:(NSString *)token error:(NSError **)error {
    NSString *escapedPath = [filePath stringByAddingPercentEncodingWithAllowedCharacters:
                             [NSCharacterSet URLPathAllowedCharacterSet]];
    NSString *base = [self requestBase];
    NSString *url = [NSString stringWithFormat:@"%@/file/bot%@/%@", base, token, escapedPath];
    NSData *data = TGHTTPGetRetry(url, error);
    return data;
}

+ (NSDictionary *)requestWithMethod:(NSString *)method
                               token:(NSString *)token
                                 key:(NSString *)key
                               value:(NSString *)value
                               error:(NSError **)error {
    return [self callBotMethod:method
                         token:token
                        params:(key.length ? @{key: value ?: @""} : nil)
                         error:error];
}

+ (NSDictionary *)callBotMethod:(NSString *)method
                          token:(NSString *)token
                         params:(NSDictionary<NSString *, NSString *> *)params
                          error:(NSError **)error {
    return [self callBotMethod:method
                         token:token
                        params:params
                          base:[self requestBase]
                        retry:YES
                        timeout:25.0
                         error:error];
}

+ (NSDictionary *)callBotMethod:(NSString *)method
                          token:(NSString *)token
                         params:(NSDictionary<NSString *, NSString *> *)params
                           base:(NSString *)base
                        retry:(BOOL)retry
                        timeout:(NSTimeInterval)timeout
                          error:(NSError **)error {
    if (!token.length) {
        if (error) *error = TGError(-11, @"请先绑定自己的 Telegram 机器人");
        return nil;
    }
    NSMutableCharacterSet *allowed = [[NSCharacterSet URLQueryAllowedCharacterSet] mutableCopy];
    [allowed removeCharactersInString:@"&?=+#"];

    NSMutableString *url = [NSMutableString stringWithFormat:@"%@/bot%@/%@",
                            base, token, method];
    BOOL first = YES;
    for (NSString *key in params) {
        NSString *value = params[key];
        if (![value isKindOfClass:[NSString class]]) value = [value description];
        NSString *escaped = [value stringByAddingPercentEncodingWithAllowedCharacters:allowed];
        [url appendFormat:@"%@%@=%@", first ? @"?" : @"&", key, escaped ?: @""];
        first = NO;
    }

    NSData *data = retry ? TGHTTPGetRetry(url, error) : TGHTTPGetLongPoll(url, timeout, error);
    if (!data) return nil;

    NSDictionary *json = TGJSONObject(data, error);
    if (!json) return nil;
    if (![json[@"ok"] boolValue]) {
        NSString *desc = [json[@"description"] isKindOfClass:[NSString class]]
                            ? json[@"description"] : @"Telegram API 返回失败";
        if (error) *error = TGError(-5, desc);
        return nil;
    }
    return json;
}

/// Inbox calls use the configured Bot API endpoint.
+ (NSDictionary *)callBotMethodInbox:(NSString *)method
                               token:(NSString *)token
                              params:(NSDictionary<NSString *, NSString *> *)params
                             timeout:(NSTimeInterval)timeout
                               error:(NSError **)error {
    return [self callBotMethod:method
                         token:token
                        params:params
                          base:[self requestBase]
                         retry:NO
                       timeout:timeout
                         error:error];
}

+ (void)fetchPackInfo:(NSString *)input
                token:(NSString *)token
           completion:(void (^)(NSDictionary *, NSError *))completion {
    void (^finish)(NSDictionary *, NSError *) = ^(NSDictionary *info, NSError *err) {
        if (!completion) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(info, err);
        });
    };
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *error = nil;
        NSString *pack = [self normalizePackName:input];
        NSString *botToken = TGTrim(token ?: @"");
        if (!pack.length) {
            finish(nil, TGError(-10, @"贴纸包链接格式错误"));
            return;
        }
        if (!botToken.length) {
            finish(nil, TGError(-11, @"请先填写 Bot Token"));
            return;
        }

        NSDictionary *json = [self requestWithMethod:@"getStickerSet"
                                               token:botToken
                                                 key:@"name"
                                               value:pack
                                               error:&error];
        if (!json) {
            finish(nil, error);
            return;
        }
        NSDictionary *result = json[@"result"];
        if (![result isKindOfClass:[NSDictionary class]]) {
            finish(nil, TGError(-12, @"返回结果格式异常"));
            return;
        }
        finish(result, nil);
    });
}

+ (NSData *)thumbnailDataForSticker:(NSDictionary *)sticker
                              token:(NSString *)token
                              error:(NSError **)error {
    NSDictionary *thumbInfo = sticker[@"thumbnail"];
    if (![thumbInfo isKindOfClass:[NSDictionary class]]) return nil;
    NSString *thumbID = thumbInfo[@"file_id"];
    if (![thumbID isKindOfClass:[NSString class]] || !thumbID.length) return nil;

    NSDictionary *json = [self requestWithMethod:@"getFile" token:token key:@"file_id" value:thumbID error:error];
    NSString *path = [json[@"result"][@"file_path"] isKindOfClass:[NSString class]]
                        ? json[@"result"][@"file_path"] : nil;
    if (!path.length) return nil;
    return [self downloadFile:path token:token error:error];
}

+ (void)fetchPack:(NSString *)input
            token:(NSString *)token
         progress:(TGStickerProgress)progress
       completion:(TGStickerCompletion)completion {
    [self fetchPack:input
              token:token
               mode:[self importMode]
           progress:progress
         completion:completion];
}

/// One sticker. Returns the saved path, or nil on failure.
/// Fast mode keeps Lottie (.tgs) stickers animated — they are tiny and
/// rlottie renders them locally — but uses Telegram's static preview for
/// video (.webm) stickers, which is where the old import spent its time.
+ (NSString *)importSticker:(NSDictionary *)sticker
                      token:(NSString *)botToken
                       mode:(TGStickerImportMode)mode
                        dir:(NSString *)dir
                   thumbDir:(NSString *)thumbDir
                    failure:(BOOL *)failed
                    pending:(NSDictionary * _Nullable * _Nullable)pendingOut {
    if (failed) *failed = NO;
    if (pendingOut) *pendingOut = nil;
    if (![sticker isKindOfClass:[NSDictionary class]]) {
        if (failed) *failed = YES;
        return nil;
    }

    NSString *fileID = [sticker[@"file_id"] isKindOfClass:[NSString class]] ? sticker[@"file_id"] : nil;
    if (!fileID.length) {
        if (failed) *failed = YES;
        return nil;
    }

    BOOL isAnimated = [sticker[@"is_animated"] boolValue];
    BOOL isVideo = [sticker[@"is_video"] boolValue];
    BOOL wantsStatic = (mode == TGStickerImportModeFast) && isVideo;

    NSData *bytes = nil;
    NSString *ext = @"webp";
    NSData *prefetchedThumb = nil;

    if (wantsStatic) {
        // Telegram already ships a 320px WebP preview for every sticker, so
        // there is no need to pull the 200 KB WebM/TGS and decode it.
        prefetchedThumb = [self thumbnailDataForSticker:sticker token:botToken error:nil];
        if (!prefetchedThumb.length) wantsStatic = NO;
    }

    if (wantsStatic) {
        NSData *staticGif = [TGStickerVideoConverter gifFromImageData:prefetchedThumb maxWidth:240];
        if (!staticGif.length) {
            if (failed) *failed = YES;
            return nil;
        }
        bytes = staticGif;
        ext = @"gif";
    } else {
        NSDictionary *fileJSON = [self requestWithMethod:@"getFile"
                                                   token:botToken
                                                     key:@"file_id"
                                                   value:fileID
                                                   error:nil];
        NSString *filePath = [fileJSON[@"result"][@"file_path"] isKindOfClass:[NSString class]]
                                ? fileJSON[@"result"][@"file_path"] : nil;
        if (!filePath.length) {
            if (failed) *failed = YES;
            return nil;
        }

        bytes = [self downloadFile:filePath token:botToken error:nil];
        if (!bytes.length) {
            if (failed) *failed = YES;
            return nil;
        }

        NSString *fileExt = [[filePath pathExtension] lowercaseString];
        if (isAnimated) ext = @"tgs";
        else if (isVideo) ext = @"webm";
        else if (!fileExt.length) ext = @"webp";
        else ext = fileExt;

        NSData *payload = bytes;
        if ([ext isEqualToString:@"webp"]) {
            BOOL fast = (mode == TGStickerImportModeFast);
            NSData *gif = TGConvertWebPToGIF(bytes, fast ? 240.0 : 320.0, fast ? 20 : 30);
            if (gif.length) {
                payload = gif;
                ext = @"gif";
            }
        } else if ([ext isEqualToString:@"webm"]) {
            NSData *gif = [TGStickerVideoConverter gifFromWebMData:bytes maxWidth:240 fps:16];
            if (gif.length) {
                payload = gif;
                ext = @"gif";
            } else {
                NSData *thumbData = [self thumbnailDataForSticker:sticker token:botToken error:nil];
                NSData *staticGif = [TGStickerVideoConverter gifFromImageData:thumbData maxWidth:240];
                if (staticGif.length) {
                    payload = staticGif;
                    ext = @"gif";
                    prefetchedThumb = thumbData;
                }
            }
        } else if ([ext isEqualToString:@"tgs"]) {
            int lottieFPS = (mode == TGStickerImportModeFast) ? 12 : 16;
            NSData *lottieGif = [TGStickerLottieConverter gifFromTGSData:bytes maxWidth:240 fps:lottieFPS];
            if (lottieGif.length) {
                payload = lottieGif;
                ext = @"gif";
            } else {
                NSData *thumbData = [self thumbnailDataForSticker:sticker token:botToken error:nil];
                NSData *staticGif = [TGStickerVideoConverter gifFromImageData:thumbData maxWidth:240];
                if (staticGif.length) {
                    payload = staticGif;
                    ext = @"gif";
                    prefetchedThumb = thumbData;
                }
            }
        }
        bytes = payload;
    }

    // MD5 naming, same as sub_A8624
    NSString *name = [TGMD5Hex(bytes) stringByAppendingPathExtension:ext];
    NSString *dest = [dir stringByAppendingPathComponent:name];

    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:dest]) {
        if (![bytes writeToFile:dest options:NSDataWritingAtomic error:nil]) {
            if (failed) *failed = YES;
            return nil;
        }
        [fm setAttributes:@{NSFileProtectionKey: NSFileProtectionNone,
                            NSFilePosixPermissions: @(0644)}
               ofItemAtPath:dest error:nil];
    }

    // Thumbnail: jpg for still/webp/tgs/webm, gif for gif.
    NSData *thumb = nil;
    // A fast-mode video sticker is a single-frame GIF; keep its preview as jpg
    // so the later animated upgrade can overwrite the same file.
    NSString *thumbExt = ([ext isEqualToString:@"gif"] && !wantsStatic) ? @"gif" : @"jpg";
    if ([ext isEqualToString:@"gif"]) {
        thumb = wantsStatic ? TGJPEGThumbnailData(bytes, 256.0)
                            : TGGIFThumbnailData(bytes, 256.0);
    } else {
        thumb = TGJPEGThumbnailData(bytes, 256.0);
    }
    if (!thumb.length && prefetchedThumb.length) {
        thumb = TGJPEGThumbnailData(prefetchedThumb, 256.0);
    }
    if (!thumb.length) {
        NSDictionary *thumbInfo = sticker[@"thumbnail"];
        NSString *thumbFileID = [thumbInfo isKindOfClass:[NSDictionary class]] ? thumbInfo[@"file_id"] : nil;
        if ([thumbFileID isKindOfClass:[NSString class]] && thumbFileID.length) {
            NSDictionary *tj = [self requestWithMethod:@"getFile"
                                                 token:botToken
                                                   key:@"file_id"
                                                 value:thumbFileID
                                                 error:nil];
            NSString *tp = [tj[@"result"][@"file_path"] isKindOfClass:[NSString class]]
                              ? tj[@"result"][@"file_path"] : nil;
            if (tp.length) {
                NSData *td = [self downloadFile:tp token:botToken error:nil];
                thumb = TGJPEGThumbnailData(td, 256.0);
            }
        }
    }
    if (thumb.length) {
        NSString *thumbPath = [thumbDir stringByAppendingPathComponent:
            [[name stringByDeletingPathExtension] stringByAppendingPathExtension:thumbExt]];
        if (![fm fileExistsAtPath:thumbPath]) {
            [thumb writeToFile:thumbPath options:NSDataWritingAtomic error:nil];
            [fm setAttributes:@{NSFileProtectionKey: NSFileProtectionNone,
                                NSFilePosixPermissions: @(0644)}
                   ofItemAtPath:thumbPath error:nil];
        }
    }

    if (pendingOut && wantsStatic) {
        *pendingOut = @{@"sticker": sticker, @"path": dest};
    }

    return dest;
}

+ (void)fetchPack:(NSString *)input
            token:(NSString *)token
             mode:(TGStickerImportMode)mode
         progress:(TGStickerProgress)progress
       completion:(TGStickerCompletion)completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *error = nil;
        NSString *pack = [self normalizePackName:input];
        NSString *botToken = TGTrim(token ?: @"");
        if (!pack.length) {
            TGFinish(completion, nil, nil, TGError(-10, @"贴纸包链接格式错误"));
            return;
        }
        if (!botToken.length) {
            TGFinish(completion, nil, nil, TGError(-11, @"请先填写 Bot Token"));
            return;
        }

        TGReport(progress, 0, 0, @"获取贴纸包信息…");
        NSDictionary *json = [self requestWithMethod:@"getStickerSet"
                                               token:botToken
                                                 key:@"name"
                                               value:pack
                                               error:&error];
        if (!json) {
            TGFinish(completion, nil, nil, error);
            return;
        }
        NSDictionary *setInfo = json[@"result"];
        if (![setInfo isKindOfClass:[NSDictionary class]]) {
            TGFinish(completion, nil, nil, TGError(-12, @"返回结果格式异常"));
            return;
        }

        NSArray *stickers = setInfo[@"stickers"];
        if (![stickers isKindOfClass:[NSArray class]]) stickers = @[];

        // Category: title -> sanitized pack name -> 默认文案
        NSString *title = [setInfo[@"title"] isKindOfClass:[NSString class]] ? setInfo[@"title"] : nil;
        NSString *category = TGSanitizeCategory(title ?: @"") ?: TGSanitizeCategory(pack) ?: kTGFallbackCategory;

        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        NSMutableArray *categories = [[defaults arrayForKey:kTGCategoriesKey] mutableCopy] ?: [NSMutableArray array];
        if (![categories isKindOfClass:[NSMutableArray class]]) {
            categories = [NSMutableArray array];
        }
        // Re-importing the same pack should refresh the same category instead
        // of piling up 标题_2 / 标题_3 copies.
        NSMutableDictionary *packs = [[defaults dictionaryForKey:kTGCategoryPacksKey] mutableCopy]
                                       ?: [NSMutableDictionary dictionary];
        BOOL samePack = [packs[category] isEqualToString:pack];
        if (!samePack &&
            ([categories containsObject:category] || [category isEqualToString:kTGDefaultCategory])) {
            NSInteger index = 2;
            NSString *candidate = nil;
            do {
                candidate = [NSString stringWithFormat:@"%@_%ld", category, (long)index];
                index++;
            } while ([categories containsObject:candidate] && index <= 100);
            category = candidate;
        }
        if (![categories containsObject:category]) [categories addObject:category];
        [defaults setObject:categories forKey:kTGCategoriesKey];
        packs[category] = pack;
        [defaults setObject:packs forKey:kTGCategoryPacksKey];
        [defaults synchronize];

        NSString *dir = [self categoryDirectory:category];
        NSString *thumbDir = [self thumbnailDirectory:category];

        NSUInteger total = stickers.count;
        TGPostImportStarted(category, (NSInteger)total);
        NSMutableArray<NSString *> *saved = [NSMutableArray arrayWithCapacity:total];
        NSMutableArray<NSDictionary *> *pendingUpgrades = [NSMutableArray array];
        NSLock *savedLock = [[NSLock alloc] init];
        __block NSInteger failures = 0;
        __block NSInteger finished = 0;

        TGReport(progress, 0, (NSInteger)total,
                 [NSString stringWithFormat:@"准备拉取 0/%lu", (unsigned long)total]);

        if (total > 0) {
            NSOperationQueue *queue = [[NSOperationQueue alloc] init];
            queue.maxConcurrentOperationCount = TGImportConcurrency(mode);
            queue.qualityOfService = NSQualityOfServiceUtility;

            dispatch_semaphore_t done = dispatch_semaphore_create(0);

            for (NSUInteger i = 0; i < total; i++) {
                NSDictionary *sticker = stickers[i];
                [queue addOperationWithBlock:^{
                    @autoreleasepool {
                        BOOL failed = NO;
                        NSDictionary *pending = nil;
                        NSString *path = [self importSticker:sticker
                                                       token:botToken
                                                        mode:mode
                                                         dir:dir
                                                    thumbDir:thumbDir
                                                     failure:&failed
                                                     pending:&pending];
                        NSInteger count = 0;
                        NSInteger failureCount = 0;
                        [savedLock lock];
                        if (path) [saved addObject:path];
                        else failures++;
                        if (path && pending) [pendingUpgrades addObject:pending];
                        finished++;
                        count = saved.count;
                        failureCount = failures;
                        [savedLock unlock];

                        TGReport(progress, finished, (NSInteger)total,
                                 [NSString stringWithFormat:@"拉取中 %ld/%lu（成功 %ld）",
                                  (long)finished, (unsigned long)total, (long)count]);
                        // Stream it out: the panel can show this sticker now
                        // instead of waiting for the whole pack.
                        if (path) {
                            // `pending` means "saved as Telegram's static preview,
                            // animated version still to come".
                            TGPostImport(category, path, pending == nil);
                        }
                        (void)failureCount;
                    }
                }];
            }

            [queue addBarrierBlock:^{ dispatch_semaphore_signal(done); }];
            dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW,
                                                        (int64_t)(600 * NSEC_PER_SEC)));
        }

        NSMutableDictionary *info = [setInfo mutableCopy] ?: [NSMutableDictionary dictionary];
        info[@"_category"] = category;
        info[@"_directory"] = dir;
        info[@"_savedCount"] = @(saved.count);
        info[@"_failureCount"] = @(failures);
        if (pendingUpgrades.count) info[@"_pendingUpgrade"] = [pendingUpgrades copy];

        TGReport(progress, (NSInteger)total, (NSInteger)total,
                 [NSString stringWithFormat:@"完成：成功 %lu / 共 %lu",
                  (unsigned long)saved.count, (unsigned long)total]);
        TGFinish(completion, info, saved, nil);
    });
}


#pragma mark - Categories

+ (NSString *)inboxCategory {
    return kTGInboxCategoryName;
}

+ (BOOL)inboxEnabled {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    id stored = [defaults objectForKey:kTGInboxEnabledKey];
    // Off by default: polling only runs when the user explicitly turns it on,
    // so a fresh install makes no background requests at all.
    if (stored == nil) return NO;
    return [defaults boolForKey:kTGInboxEnabledKey];
}

+ (void)setInboxEnabled:(BOOL)enabled {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setBool:enabled forKey:kTGInboxEnabledKey];
    [defaults synchronize];
}

/// Pack title cache so a burst of stickers from the same pack costs one call.
static NSMutableDictionary<NSString *, NSString *> *TGSetTitleCache(void) {
    static NSMutableDictionary *cache = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    return cache;
}

+ (NSString *)categoryForStickerSet:(NSString *)setName token:(NSString *)token {
    if (!setName.length) return nil;
    NSMutableDictionary *cache = TGSetTitleCache();
    @synchronized (cache) {
        NSString *cached = cache[setName];
        if (cached.length) return cached;
    }

    NSString *title = nil;
    NSDictionary *json = [self requestWithMethod:@"getStickerSet"
                                           token:token
                                             key:@"name"
                                           value:setName
                                           error:nil];
    id value = json[@"result"][@"title"];
    if ([value isKindOfClass:[NSString class]]) title = TGSanitizeCategory(value);
    if (!title.length) title = TGSanitizeCategory(setName);
    if (title.length) {
        @synchronized (cache) { cache[setName] = title; }
    }
    return title;
}

/// Pull one incoming message out of getUpdates and save it.
/// Returns YES when at least one file landed.
+ (BOOL)importInboxMessage:(NSDictionary *)message token:(NSString *)token {
    if (![message isKindOfClass:[NSDictionary class]]) return NO;

    NSDictionary *sticker = [message[@"sticker"] isKindOfClass:[NSDictionary class]]
                                ? message[@"sticker"] : nil;
    NSDictionary *document = [message[@"document"] isKindOfClass:[NSDictionary class]]
                                ? message[@"document"] : nil;
    NSArray *photos = [message[@"photo"] isKindOfClass:[NSArray class]] ? message[@"photo"] : nil;

    NSMutableDictionary *item = nil;
    NSString *setName = nil;

    if (sticker) {
        item = [sticker mutableCopy];
        setName = [sticker[@"set_name"] isKindOfClass:[NSString class]] ? sticker[@"set_name"] : nil;
    } else if (document) {
        NSString *fileID = document[@"file_id"];
        NSString *name = [document[@"file_name"] isKindOfClass:[NSString class]] ? document[@"file_name"] : nil;
        NSString *mime = [document[@"mime_type"] isKindOfClass:[NSString class]] ? document[@"mime_type"] : nil;
        if (![fileID isKindOfClass:[NSString class]] || !fileID.length) return NO;
        if (![name.lowercaseString hasSuffix:@".tgs"] &&
            ![mime isEqualToString:@"application/x-tgsticker"] &&
            ![mime hasPrefix:@"image/"] &&
            ![mime isEqualToString:@"video/webm"]) {
            return NO;   // zip / mp4 / voice: nothing we can render
        }
        item = [@{@"file_id": fileID} mutableCopy];
        if ([name.lowercaseString hasSuffix:@".tgs"] || [mime isEqualToString:@"application/x-tgsticker"]) {
            item[@"is_animated"] = @YES;
        } else if ([mime isEqualToString:@"video/webm"]) {
            item[@"is_video"] = @YES;
        }
    } else if (photos.count) {
        NSDictionary *largest = photos.lastObject;
        NSString *fileID = largest[@"file_id"];
        if (![fileID isKindOfClass:[NSString class]] || !fileID.length) return NO;
        item = [@{@"file_id": fileID} mutableCopy];
    } else {
        return NO;
    }

    NSString *category = [self categoryForStickerSet:setName token:token] ?: kTGInboxCategoryName;

    // Show the notice the moment the message is accepted, not when the (possibly
    // multi-second) pack import finishes. Two lines at most, 11pt pill.
    NSString *notice = setName.length
        ? @"收到新表情，正在导入整包…"
        : @"收到新表情，正在导入…";
    [LEToast show:notice duration:3.0];

    // Everything below runs on the inbox import queue, never on the poll
    // thread: a pack import can take a while, and holding the getUpdates loop
    // would delay the next message.
    static dispatch_queue_t importQueue = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        importQueue = dispatch_queue_create("org.wxtg.tweak.inbox", DISPATCH_QUEUE_SERIAL);
    });

    NSDictionary *itemCopy = [item copy];
    dispatch_async(importQueue, ^{
        NSString *resolvedCategory = category;
        // First sticker seen from a pack: pull the whole pack. Sending one
        // sticker to the bot is the natural "I want this pack" gesture, and
        // fast mode makes it a couple of seconds.
        if (setName.length && ![[self categories] containsObject:resolvedCategory]) {
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            __block NSInteger packCount = 0;
            __block NSArray *pendingList = nil;
            [self fetchPack:setName
                      token:token
                       mode:TGStickerImportModeFast
                   progress:nil
                 completion:^(NSDictionary *info, NSArray<NSString *> *paths, NSError *error) {
                packCount = paths.count;
                NSArray *pending = info[@"_pendingUpgrade"];
                if ([pending isKindOfClass:[NSArray class]] && pending.count) pendingList = pending;
                dispatch_semaphore_signal(done);
            }];
            dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW,
                                                        (int64_t)(240 * NSEC_PER_SEC)));
            if (packCount > 0) {
                // Same as the manual import: video stickers land as stills and
                // are converted to animated GIFs right after.
                if (pendingList.count) {
                    [self upgradePendingStickers:pendingList
                                        category:resolvedCategory
                                        progress:nil
                                      completion:^(NSInteger upgraded) {
                        if (upgraded > 0) [LEToast show:@"动画已生成" duration:1.2];
                    }];
                } else {
                    [LEToast hideProgress];
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    [[NSNotificationCenter defaultCenter]
                        postNotificationName:@"LocalEmoji_FavoritesDidChange" object:nil];
                });
                return;
            }
            // Pack fetch failed (private pack / rate limit): keep at least the
            // single sticker that was sent.
        }

        [self ensureCategory:resolvedCategory];
        NSString *dir = [self categoryDirectory:resolvedCategory];
        NSString *thumbDir = [self thumbnailDirectory:resolvedCategory];
        BOOL failed = NO;
        NSDictionary *pending = nil;
        NSString *path = [self importSticker:itemCopy
                                       token:token
                                        mode:TGStickerImportModeFast
                                         dir:dir
                                    thumbDir:thumbDir
                                     failure:&failed
                                     pending:&pending];
        if (!path) return;

        // A video sticker was saved as Telegram's static preview so it appears
        // instantly. Convert it to a real animated GIF now, otherwise the
        // imported sticker stays frozen (which is what the inbox used to do).
        if (pending) {
            [self upgradePendingStickers:@[pending]
                                category:resolvedCategory
                                progress:nil
                              completion:^(NSInteger upgraded) {
                if (upgraded > 0) {
                    [LEToast show:@"动画已生成" duration:1.2];
                }
            }];
        } else {
            [LEToast hideProgress];
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName:@"LocalEmoji_FavoritesDidChange"
                                                                object:nil];
        });
    });
    return YES;
}

/// 15s keeps the Worker's own upstream fetch comfortably inside Cloudflare's
/// subrequest window, and still means only ~4 requests/minute when idle.
static const NSInteger kTGInboxHoldSeconds = 15;

+ (void)resetInboxOwner {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults removeObjectForKey:kTGInboxOwnerKey];
    [defaults synchronize];
}

+ (BOOL)inboxPaired {
    return [[NSUserDefaults standardUserDefaults] objectForKey:kTGInboxOwnerKey] != nil;
}

/// One getUpdates round trip. `hold` is the long-poll timeout: the request is
/// parked server-side and answered the instant a message shows up, so idle
/// cost is one request per `hold` seconds instead of a poll every few seconds.
/// Returns the number of imported files, and sets *shouldContinue to NO when
/// the caller should stop looping (disabled, offline, bad token).
+ (NSInteger)drainInboxWithHold:(NSInteger)hold
                       continue:(BOOL *)shouldContinue
                          error:(NSError **)outError {
    if (shouldContinue) *shouldContinue = NO;
    if (![self inboxEnabled]) return 0;

    NSString *token = [self defaultBotToken];
    if (!token.length) {
        if (outError) *outError = TGError(-11, @"没有可用的 Bot Token");
        return 0;
    }

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSInteger offset = [defaults integerForKey:kTGInboxOffsetKey];
    NSInteger added = 0;
    NSError *lastError = nil;

    // First run: Telegram keeps updates for 24h, so a fresh offset of 0 would
    // replay a day of history. Peek at the newest update and start there
    // (inclusive), which still catches the sticker sent just now.
    if (offset <= 0) {
        NSDictionary *tail = [self callBotMethodInbox:@"getUpdates"
                                                token:token
                                               params:@{@"offset": @"-1",
                                                        @"limit": @"1",
                                                        @"timeout": @"0"}
                                              timeout:20.0
                                                error:nil];
        NSArray *tailResults = tail[@"result"];
        if ([tailResults isKindOfClass:[NSArray class]] && tailResults.count) {
            offset = [tailResults.lastObject[@"update_id"] integerValue];
            [defaults setInteger:offset forKey:kTGInboxOffsetKey];
            [defaults synchronize];
        } else if (tail) {
            // Bot has never received anything. Mark "peeked" with 1 so the
            // probe is not repeated on every poll; update ids are far larger,
            // so nothing is skipped.
            offset = 1;
            [defaults setInteger:offset forKey:kTGInboxOffsetKey];
            [defaults synchronize];
        }
    }

    NSMutableDictionary *params = [@{
        @"timeout": [NSString stringWithFormat:@"%ld", (long)MAX(hold, 0)],
        @"limit": @"100",
        @"allowed_updates": @"[\"message\"]",
    } mutableCopy];
    if (offset > 0) params[@"offset"] = [NSString stringWithFormat:@"%ld", (long)offset];

    NSDictionary *json = [self callBotMethodInbox:@"getUpdates"
                                            token:token
                                           params:params
                                          timeout:(hold > 0 ? hold + 10.0 : 20.0)
                                            error:&lastError];
    if (!json) {
        // A dead proxy answers nothing for the whole hold window. Drop the
        // cached base so the next round re-probes and can fall back.
        if (lastError.code == -2 || lastError.code == -3) {
            [self resetResolvedBase];
        }
        // A webhook on the bot makes getUpdates answer 409. Drop it once and
        // retry — the bot exists only for this inbox anyway.
        if (lastError.code == -5 &&
            [lastError.localizedDescription.lowercaseString containsString:@"webhook"]) {
            [self callBotMethodInbox:@"deleteWebhook" token:token params:nil timeout:20.0 error:nil];
            json = [self callBotMethodInbox:@"getUpdates" token:token params:params timeout:(hold > 0 ? hold + 10.0 : 20.0) error:&lastError];
        }
        if (!json) {
            if (outError) *outError = lastError;
            return 0;
        }
    }

    NSArray *results = json[@"result"];
    if (![results isKindOfClass:[NSArray class]] || !results.count) {
        if (shouldContinue) *shouldContinue = YES;
        return 0;
    }

    NSNumber *owner = [defaults objectForKey:kTGInboxOwnerKey];
    // Two overlapping poll loops (e.g. one request survived a background/
    // foreground cycle) must not import the same update twice.
    static NSInteger lastHandledUpdateID = 0;
    for (NSDictionary *update in results) {
        NSInteger updateID = [update[@"update_id"] integerValue];
        if (updateID >= offset) offset = updateID + 1;
        if (updateID <= lastHandledUpdateID) continue;
        lastHandledUpdateID = updateID;

        NSDictionary *message = [update[@"message"] isKindOfClass:[NSDictionary class]]
                                    ? update[@"message"] : nil;
        if (!message) continue;

        NSNumber *from = message[@"from"][@"id"];
        if (![from isKindOfClass:[NSNumber class]]) continue;

        // Auto-bind the first account that talks to this personal bot, so a
        // leaked token cannot be used to feed the panel from elsewhere.
        if (!owner) {
            owner = from;
            [defaults setObject:owner forKey:kTGInboxOwnerKey];
            [defaults synchronize];
        }
        if (![from isEqualToNumber:owner]) continue;

        @autoreleasepool {
            if ([self importInboxMessage:message token:token]) added++;
        }
    }

    [defaults setInteger:offset forKey:kTGInboxOffsetKey];
    [defaults synchronize];

    if (shouldContinue) *shouldContinue = YES;
    return added;
}

+ (void)fetchInboxWithCompletion:(void (^)(NSInteger, NSError *))completion {
    if (![self inboxEnabled]) {
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(0, nil); });
        return;
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *error = nil;
        BOOL keepGoing = YES;
        NSInteger added = 0;
        // timeout=0: answer immediately with whatever is queued.
        added += [self drainInboxWithHold:0 continue:&keepGoing error:&error];
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(added, added ? nil : error);
            });
        }
    });
}

#pragma mark - Inbox long polling

static BOOL gInboxPolling = NO;
static NSInteger gInboxGeneration = 0;

+ (BOOL)inboxPolling {
    @synchronized (self) { return gInboxPolling; }
}

+ (void)stopInboxPolling {
    @synchronized (self) {
        gInboxPolling = NO;
        gInboxGeneration++;
    }
}

+ (void)startInboxPolling {
    if (![self inboxEnabled] || ![self hasCustomBotToken]) return;

    @synchronized (self) {
        if (gInboxPolling) return;
        gInboxPolling = YES;
        gInboxGeneration++;
    }

    // One long-poll chain. Each iteration holds the request open for
    // kTGInboxHoldSeconds, so an idle app makes ~4 requests/minute — the
    // same order as a heartbeat, and far cheaper than polling every 10s.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        // Probe first: a broken proxy would otherwise make every request sit
        // for the full hold window before failing.
        BOOL hasBase = NO;
        @synchronized (self) { hasBase = (gResolvedBase.length > 0); }
        if (!hasBase && ![self probeConnectivityBlocking]) {
            [self stopInboxPolling];
            return;
        }

        NSInteger backoff = 0;
        NSInteger failures = 0;
        for (;;) {
            NSInteger generation = 0;
            BOOL running = NO;
            @synchronized (self) {
                running = gInboxPolling;
                generation = gInboxGeneration;
            }
            if (!running) break;
            if (![self inboxEnabled]) {
                [self stopInboxPolling];
                break;
            }

            NSError *error = nil;
            BOOL keepGoing = YES;
            NSInteger added = [self drainInboxWithHold:kTGInboxHoldSeconds
                                              continue:&keepGoing
                                                 error:&error];
            if (added > 0) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [[NSNotificationCenter defaultCenter]
                        postNotificationName:@"LocalEmoji_FavoritesDidChange" object:nil];
                });
            }

            if (!keepGoing) {
                // Token / network trouble: back off instead of hammering.
                failures++;
                backoff = MIN(backoff + 5, 60);
                if (failures >= 3) {
                    // Recheck connectivity once before giving up.
                    [self resetResolvedBase];
                    if (![self probeConnectivityBlocking]) {
                        [self stopInboxPolling];
                        return;
                    }
                    failures = 0;
                }
            } else {
                backoff = 0;
                failures = 0;
            }

            NSInteger sleepFor = backoff;
            while (sleepFor > 0) {
                [NSThread sleepForTimeInterval:1.0];
                sleepFor--;
                @synchronized (self) {
                    if (!gInboxPolling || gInboxGeneration != generation) return;
                }
            }

            @synchronized (self) {
                if (!gInboxPolling || gInboxGeneration != generation) return;
            }
        }
    });
}

+ (void)upgradePendingStickers:(NSArray<NSDictionary *> *)pending
                      category:(NSString *)category
                      progress:(TGStickerProgress)progress
                    completion:(void (^)(NSInteger))completion {
    if (!pending.count) {
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(0); });
        return;
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *token = [self defaultBotToken];
        NSString *thumbDir = [self thumbnailDirectory:category];
        NSInteger upgraded = 0;
        NSInteger index = 0;

        for (NSDictionary *entry in pending) {
            @autoreleasepool {
                index++;
                NSDictionary *sticker = entry[@"sticker"];
                NSString *path = entry[@"path"];
                if (![sticker isKindOfClass:[NSDictionary class]] || !path.length) continue;

                TGReport(progress, index, (NSInteger)pending.count,
                         [NSString stringWithFormat:@"动画升级 %ld/%lu",
                          (long)index, (unsigned long)pending.count]);

                NSString *fileID = [sticker[@"file_id"] isKindOfClass:[NSString class]]
                                      ? sticker[@"file_id"] : nil;
                if (!fileID.length) continue;
                NSDictionary *fileJSON = [self requestWithMethod:@"getFile"
                                                           token:token
                                                             key:@"file_id"
                                                           value:fileID
                                                           error:nil];
                NSString *filePath = [fileJSON[@"result"][@"file_path"] isKindOfClass:[NSString class]]
                                        ? fileJSON[@"result"][@"file_path"] : nil;
                if (!filePath.length) continue;
                NSData *webm = [self downloadFile:filePath token:token error:nil];
                if (!webm.length) continue;
                NSData *gif = [TGStickerVideoConverter gifFromWebMData:webm maxWidth:240 fps:16];
                if (!gif.length) continue;

                // Overwrite in place: the filename is the MD5 of the old static
                // frame, but WeChat hashes the bytes again when sending, and
                // keeping the name preserves ordering and favorites copies.
                if (![gif writeToFile:path options:NSDataWritingAtomic error:nil]) continue;
                [[NSFileManager defaultManager]
                    setAttributes:@{NSFileProtectionKey: NSFileProtectionNone,
                                    NSFilePosixPermissions: @(0644)}
                     ofItemAtPath:path error:nil];

                NSString *base = [path.lastPathComponent stringByDeletingPathExtension];
                // Overwrite the existing .jpg preview (it wins the lookup), so
                // the grid shows the new frame without a second thumbnail.
                NSData *thumb = TGJPEGThumbnailData(gif, 256.0);
                if (thumb.length) {
                    NSString *thumbPath = [thumbDir stringByAppendingPathComponent:
                        [base stringByAppendingPathExtension:@"jpg"]];
                    [thumb writeToFile:thumbPath options:NSDataWritingAtomic error:nil];
                }
                upgraded++;

                // The file changed on disk, so the panel must drop its cached
                // still frame and re-decode — otherwise it keeps showing the
                // static preview forever.
                TGPostStickerUpgraded(category, path);
                dispatch_async(dispatch_get_main_queue(), ^{
                    [LEToast updateProgress:[NSString stringWithFormat:@"已转动画 %ld/%lu",
                                             (long)upgraded, (unsigned long)pending.count]];
                });
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            [LEToast hideProgress];
            [[NSNotificationCenter defaultCenter]
                postNotificationName:@"LocalEmoji_FavoritesDidChange" object:nil];
            if (completion) completion(upgraded);
        });
    });
}

+ (NSString *)favoritesCategory {
    return kTGFavoritesCategory;
}

+ (NSArray<NSString *> *)categories {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    id stored = [defaults objectForKey:kTGCategoriesKey];
    NSMutableArray *result = [NSMutableArray array];
    if ([stored isKindOfClass:[NSArray class]]) {
        for (id item in stored) {
            if ([item isKindOfClass:[NSString class]] && [item length]) [result addObject:item];
        }
    }
    if (![result containsObject:kTGDefaultCategory]) [result insertObject:kTGDefaultCategory atIndex:0];
    if (![result containsObject:kTGFavoritesCategory]) {
        NSUInteger index = [result containsObject:kTGDefaultCategory] ? 1 : 0;
        [result insertObject:kTGFavoritesCategory atIndex:index];
    }
    return result;
}

+ (void)ensureCategory:(NSString *)name {
    NSString *clean = TGSanitizeCategory(name ?: @"");
    if (!clean.length) return;
    NSMutableArray *list = [[self categories] mutableCopy];
    if (![list containsObject:clean]) {
        [list addObject:clean];
        [[NSUserDefaults standardUserDefaults] setObject:list forKey:kTGCategoriesKey];
        [[NSUserDefaults standardUserDefaults] synchronize];
    }
    [self categoryDirectory:clean];
    [self thumbnailDirectory:clean];
}

+ (void)removeCategory:(NSString *)name {
    NSString *clean = name;
    if (!clean.length || [clean isEqualToString:kTGDefaultCategory]) return;
    NSMutableArray *list = [[self categories] mutableCopy];
    [list removeObject:clean];
    [[NSUserDefaults standardUserDefaults] setObject:list forKey:kTGCategoriesKey];
    NSMutableDictionary *packs = [[[NSUserDefaults standardUserDefaults]
                                      dictionaryForKey:kTGCategoryPacksKey] mutableCopy];
    if (packs) {
        [packs removeObjectForKey:clean];
        [[NSUserDefaults standardUserDefaults] setObject:packs forKey:kTGCategoryPacksKey];
    }
    [[NSUserDefaults standardUserDefaults] synchronize];

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = [[self localFavoritesRoot] stringByAppendingPathComponent:clean];
    NSString *thumb = [[self localFavoritesRoot] stringByAppendingPathComponent:
                        [NSString stringWithFormat:@"%@缩略图", clean]];
    [fm removeItemAtPath:dir error:nil];
    [fm removeItemAtPath:thumb error:nil];
}

+ (void)renameCategory:(NSString *)oldName to:(NSString *)newName {
    NSString *clean = TGSanitizeCategory(newName ?: @"");
    if (!oldName.length || !clean.length || [oldName isEqualToString:clean]) return;
    if ([oldName isEqualToString:kTGDefaultCategory]) return;

    NSMutableArray *list = [[self categories] mutableCopy];
    if ([list containsObject:clean]) return;
    NSUInteger index = [list indexOfObject:oldName];
    if (index == NSNotFound) return;
    list[index] = clean;
    [[NSUserDefaults standardUserDefaults] setObject:list forKey:kTGCategoriesKey];
    NSMutableDictionary *packs = [[[NSUserDefaults standardUserDefaults]
                                      dictionaryForKey:kTGCategoryPacksKey] mutableCopy];
    if (packs) {
        NSString *pack = packs[oldName];
        [packs removeObjectForKey:oldName];
        if (pack) packs[clean] = pack;
        [[NSUserDefaults standardUserDefaults] setObject:packs forKey:kTGCategoryPacksKey];
    }
    [[NSUserDefaults standardUserDefaults] synchronize];

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *root = [self localFavoritesRoot];
    NSString *oldDir = [root stringByAppendingPathComponent:oldName];
    NSString *newDir = [root stringByAppendingPathComponent:clean];
    if ([fm fileExistsAtPath:oldDir]) [fm moveItemAtPath:oldDir toPath:newDir error:nil];

    NSString *oldThumb = [root stringByAppendingPathComponent:
                          [NSString stringWithFormat:@"%@缩略图", oldName]];
    NSString *newThumb = [root stringByAppendingPathComponent:
                          [NSString stringWithFormat:@"%@缩略图", clean]];
    if ([fm fileExistsAtPath:oldThumb]) [fm moveItemAtPath:oldThumb toPath:newThumb error:nil];
}

+ (NSArray<NSString *> *)filesInCategory:(NSString *)category {
    NSString *dir = [self categoryDirectory:category];
    NSArray *items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil] ?: @[];
    NSMutableArray *result = [NSMutableArray array];
    for (NSString *item in items) {
        if ([item hasPrefix:@"."]) continue;
        BOOL isDir = NO;
        NSString *full = [dir stringByAppendingPathComponent:item];
        if ([[NSFileManager defaultManager] fileExistsAtPath:full isDirectory:&isDir] && isDir) continue;
        NSString *ext = item.pathExtension.lowercaseString;
        if (![@[@"gif", @"webp", @"tgs", @"webm", @"png", @"jpg", @"jpeg"] containsObject:ext]) continue;
        [result addObject:full];
    }
    return [result sortedArrayUsingSelector:@selector(compare:)];
}

+ (NSString *)thumbnailPathForFile:(NSString *)file category:(NSString *)category {
    NSString *thumbDir = [self thumbnailDirectory:category];
    NSString *base = [file stringByDeletingPathExtension].lastPathComponent;
    NSArray *exts = @[@"jpg", @"gif", @"png", @"jpeg"];
    for (NSString *ext in exts) {
        NSString *candidate = [thumbDir stringByAppendingPathComponent:
                               [base stringByAppendingPathExtension:ext]];
        if ([[NSFileManager defaultManager] fileExistsAtPath:candidate]) return candidate;
    }
    return nil;
}

@end
