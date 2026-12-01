#import "TGStickerLottieConverter.h"
#import <UIKit/UIKit.h>
#import <ImageIO/ImageIO.h>
#import <zlib.h>

#include <vector>
#include <string>
#include "rlottie.h"

static NSData *TGInflateGzip(NSData *data) {
    if (data.length < 2) return nil;
    const unsigned char *bytes = (const unsigned char *)data.bytes;
    if (!(bytes[0] == 0x1f && bytes[1] == 0x8b)) return data;

    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    if (inflateInit2(&stream, 31) != Z_OK) return nil;

    stream.next_in = (Bytef *)data.bytes;
    stream.avail_in = (uInt)data.length;

    NSMutableData *out = [NSMutableData dataWithLength:MAX(data.length * 4, 64 * 1024)];
    int status = Z_OK;
    while (status == Z_OK) {
        if (stream.total_out >= out.length) {
            [out increaseLengthBy:64 * 1024];
        }
        stream.next_out = (Bytef *)out.mutableBytes + stream.total_out;
        stream.avail_out = (uInt)(out.length - stream.total_out);
        status = inflate(&stream, Z_NO_FLUSH);
        if (status == Z_STREAM_END) break;
        if (status != Z_OK && status != Z_BUF_ERROR) {
            inflateEnd(&stream);
            return nil;
        }
    }
    inflateEnd(&stream);
    if (status != Z_STREAM_END) return nil;
    [out setLength:stream.total_out];
    return out;
}

static NSData *TGEncodeGIF(NSArray *images, double fps) {
    if (!images.count) return nil;
    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)out,
                                                                  CFSTR("com.compuserve.gif"),
                                                                  images.count, NULL);
    if (!dest) return nil;
    CGImageDestinationSetProperties(dest, (__bridge CFDictionaryRef)@{
        (NSString *)kCGImagePropertyGIFDictionary: @{(NSString *)kCGImagePropertyGIFLoopCount: @0}
    });
    double delay = MAX(1.0 / MAX(fps, 1.0), 0.04);
    NSDictionary *props = @{
        (NSString *)kCGImagePropertyGIFDictionary: @{
            (NSString *)kCGImagePropertyGIFDelayTime: @(delay),
            (NSString *)kCGImagePropertyGIFUnclampedDelayTime: @(delay)
        }
    };
    for (id image in images) {
        CGImageDestinationAddImage(dest, (__bridge CGImageRef)image, (__bridge CFDictionaryRef)props);
    }
    BOOL ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    return ok && out.length ? out : nil;
}

@implementation TGStickerLottieConverter

+ (NSData *)gifFromTGSData:(NSData *)data maxWidth:(int)maxWidth fps:(int)fps {
    if (!data.length) return nil;
    NSData *jsonData = TGInflateGzip(data);
    if (!jsonData.length) return nil;

    std::string json((const char *)jsonData.bytes, jsonData.length);
    auto animation = rlottie::Animation::loadFromData(json, "", "", false);
    if (!animation) return nil;

    size_t width = 0, height = 0;
    animation->size(width, height);
    if (width == 0 || height == 0) return nil;

    double duration = animation->duration();   // seconds
    if (duration <= 0) duration = 1.0;
    int frameCount = (int)lround(duration * MAX(fps, 1));
    frameCount = MIN(MAX(frameCount, 1), MAX(fps, 1) * 4);   // cap 4s

    size_t outW = MIN((size_t)MAX(maxWidth, 64), width);
    size_t outH = (size_t)lround((double)height * outW / (double)width);
    if (outH < 1) outH = outW;

    std::vector<uint32_t> buffer(outW * outH);
    NSMutableArray *images = [NSMutableArray arrayWithCapacity:frameCount];

    for (int i = 0; i < frameCount; i++) {
        rlottie::Surface surface(buffer.data(), (uint32_t)outW, (uint32_t)outH, (uint32_t)(outW * 4));
        animation->renderSync((size_t)i, surface);

        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef bitmap = CGBitmapContextCreate(buffer.data(), outW, outH, 8, outW * 4,
                                                    cs, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
        CGColorSpaceRelease(cs);
        if (!bitmap) continue;
        CGImageRef cg = CGBitmapContextCreateImage(bitmap);
        CGContextRelease(bitmap);
        if (cg) {
            [images addObject:(__bridge id)cg];
            CGImageRelease(cg);
        }
    }

    if (!images.count) return nil;
    return TGEncodeGIF(images, MAX(fps, 1));
}

@end
