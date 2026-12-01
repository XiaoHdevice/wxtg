#import "TGStickerVideoConverter.h"
#import <UIKit/UIKit.h>
#import <ImageIO/ImageIO.h>

#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libswscale/swscale.h>
#include <libavutil/imgutils.h>

static NSData *TGEncodeGIF(NSArray *frames, double fps) {
    if (!frames.count) return nil;
    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)out,
                                                                  CFSTR("com.compuserve.gif"),
                                                                  frames.count, NULL);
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
    for (id frame in frames) {
        CGImageDestinationAddImage(dest, (__bridge CGImageRef)frame, (__bridge CFDictionaryRef)props);
    }
    BOOL ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    return ok && out.length ? out : nil;
}

@implementation TGStickerVideoConverter

+ (NSData *)gifFromImageData:(NSData *)data maxWidth:(int)maxWidth {
    if (!data.length) return nil;
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) return nil;
    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)@{
        (NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (NSString *)kCGImageSourceThumbnailMaxPixelSize: @(MAX(maxWidth, 64))
    });
    CFRelease(src);
    if (!cg) return nil;
    NSData *gif = TGEncodeGIF(@[(__bridge id)cg], 8.0);
    CGImageRelease(cg);
    return gif;
}

+ (NSData *)gifFromWebMData:(NSData *)data maxWidth:(int)maxWidth fps:(int)fps {
    if (data.length < 32) return nil;

    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [[NSUUID UUID].UUIDString stringByAppendingPathExtension:@"webm"]];
    if (![data writeToFile:path atomically:YES]) return nil;

    AVFormatContext *fmt = NULL;
    AVCodecContext *ctx = NULL;
    struct SwsContext *sws = NULL;
    AVPacket *packet = NULL;
    AVFrame *frame = NULL;
    uint8_t *buffer = NULL;
    NSMutableArray *images = [NSMutableArray array];

    if (avformat_open_input(&fmt, path.fileSystemRepresentation, NULL, NULL) < 0) goto cleanup;
    if (avformat_find_stream_info(fmt, NULL) < 0) goto cleanup;

    int streamIndex = av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    if (streamIndex < 0) goto cleanup;

    AVStream *stream = fmt->streams[streamIndex];
    const AVCodec *codec = avcodec_find_decoder(stream->codecpar->codec_id);
    if (!codec) goto cleanup;

    ctx = avcodec_alloc_context3(codec);
    if (!ctx) goto cleanup;
    if (avcodec_parameters_to_context(ctx, stream->codecpar) < 0) goto cleanup;
    if (avcodec_open2(ctx, codec, NULL) < 0) goto cleanup;

    int srcW = ctx->width;
    int srcH = ctx->height;
    if (srcW <= 0 || srcH <= 0) goto cleanup;

    int dstW = MIN(maxWidth, srcW);
    int dstH = (int)lround((double)srcH * dstW / (double)srcW);
    if (dstH < 1) dstH = dstW;

    sws = sws_getContext(srcW, srcH, ctx->pix_fmt, dstW, dstH, AV_PIX_FMT_BGRA,
                         SWS_BILINEAR, NULL, NULL, NULL);
    if (!sws) goto cleanup;

    buffer = av_malloc((size_t)dstW * dstH * 4);
    if (!buffer) goto cleanup;

    packet = av_packet_alloc();
    frame = av_frame_alloc();
    if (!packet || !frame) goto cleanup;

    AVRational tb = stream->time_base;
    AVRational fr = stream->avg_frame_rate;
    double srcFps = (fr.num && fr.den) ? av_q2d(fr) : 30.0;
    if (srcFps <= 1 || srcFps > 240) srcFps = 30.0;
    double interval = 1.0 / MAX(fps, 1);
    double lastSaved = -1e9;
    int maxFrames = MAX(fps, 1) * 4;

    while (av_read_frame(fmt, packet) >= 0) {
        if (packet->stream_index != streamIndex) {
            av_packet_unref(packet);
            continue;
        }
        if (avcodec_send_packet(ctx, packet) < 0) {
            av_packet_unref(packet);
            continue;
        }
        av_packet_unref(packet);

        while (avcodec_receive_frame(ctx, frame) == 0) {
            double pts = frame->pts == AV_NOPTS_VALUE ? lastSaved + interval : frame->pts * av_q2d(tb);
            if (pts - lastSaved + 1e-6 < interval) {
                av_frame_unref(frame);
                continue;
            }
            lastSaved = pts;

            uint8_t *dstData[4] = { buffer, NULL, NULL, NULL };
            int dstLines[4] = { dstW * 4, 0, 0, 0 };
            sws_scale(sws, (const uint8_t * const *)frame->data, frame->linesize,
                      0, srcH, dstData, dstLines);

            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            CGContextRef bitmap = CGBitmapContextCreate(buffer, dstW, dstH, 8, dstW * 4,
                                                       cs, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
            CGColorSpaceRelease(cs);
            if (bitmap) {
                CGImageRef cg = CGBitmapContextCreateImage(bitmap);
                if (cg) {
                    [images addObject:(__bridge id)cg];
                    CGImageRelease(cg);
                }
                CGContextRelease(bitmap);
            }
            av_frame_unref(frame);

            if ((int)images.count >= maxFrames) break;
        }
        if ((int)images.count >= maxFrames) break;
    }

    // flush
    avcodec_send_packet(ctx, NULL);
    while (avcodec_receive_frame(ctx, frame) == 0) {
        uint8_t *dstData[4] = { buffer, NULL, NULL, NULL };
        int dstLines[4] = { dstW * 4, 0, 0, 0 };
        sws_scale(sws, (const uint8_t * const *)frame->data, frame->linesize, 0, srcH, dstData, dstLines);
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef bitmap = CGBitmapContextCreate(buffer, dstW, dstH, 8, dstW * 4,
                                                   cs, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
        CGColorSpaceRelease(cs);
        if (bitmap) {
            CGImageRef cg = CGBitmapContextCreateImage(bitmap);
            if (cg) { [images addObject:(__bridge id)cg]; CGImageRelease(cg); }
            CGContextRelease(bitmap);
        }
        av_frame_unref(frame);
        if ((int)images.count >= maxFrames) break;
    }

cleanup:
    if (buffer) av_free(buffer);
    if (frame) av_frame_free(&frame);
    if (packet) av_packet_free(&packet);
    if (sws) sws_freeContext(sws);
    if (ctx) avcodec_free_context(&ctx);
    if (fmt) avformat_close_input(&fmt);
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];

    if (!images.count) return nil;
    return TGEncodeGIF(images, MAX(fps, 1));
}

@end
