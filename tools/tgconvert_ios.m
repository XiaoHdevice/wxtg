//
//  tgconvert_ios — decode a Telegram .webm sticker with FFmpeg and write GIF.
//  Build with build_tgconvert_ios.sh, run on device (arm64).
//
//  usage: tgconvert_ios input.webm output.gif [--width 512] [--fps 30]
//

#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <CoreGraphics/CoreGraphics.h>

#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libswscale/swscale.h>
#include <libavutil/imgutils.h>

static BOOL WriteGIF(NSArray *frames, NSTimeInterval delay, NSString *path) {
    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)out,
                                                                  CFSTR("com.compuserve.gif"),
                                                                  frames.count, NULL);
    if (!dest) return NO;
    CGImageDestinationSetProperties(dest, (__bridge CFDictionaryRef)@{
        (NSString *)kCGImagePropertyGIFDictionary: @{(NSString *)kCGImagePropertyGIFLoopCount: @0}
    });
    NSDictionary *props = @{
        (NSString *)kCGImagePropertyGIFDictionary: @{
            (NSString *)kCGImagePropertyGIFDelayTime: @(MAX(delay, 0.04)),
            (NSString *)kCGImagePropertyGIFUnclampedDelayTime: @(MAX(delay, 0.04))
        }
    };
    for (id frame in frames) {
        CGImageDestinationAddImage(dest, (__bridge CGImageRef)frame, (__bridge CFDictionaryRef)props);
    }
    BOOL ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    return ok && [out writeToFile:path atomically:YES];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 3) {
            fprintf(stderr, "usage: tgconvert_ios input.webm output.gif [--width 512] [--fps 30]\n");
            return 2;
        }
        NSString *input = @(argv[1]);
        NSString *output = @(argv[2]);
        int outWidth = 512;
        int outFps = 30;
        for (int i = 3; i < argc; i++) {
            if (!strcmp(argv[i], "--width") && i + 1 < argc) outWidth = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--fps") && i + 1 < argc) outFps = atoi(argv[++i]);
        }

        AVFormatContext *fmt = NULL;
        if (avformat_open_input(&fmt, input.fileSystemRepresentation, NULL, NULL) < 0) {
            fprintf(stderr, "open failed\n");
            return 3;
        }
        if (avformat_find_stream_info(fmt, NULL) < 0) {
            fprintf(stderr, "stream info failed\n");
            avformat_close_input(&fmt);
            return 3;
        }
        int streamIndex = av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
        if (streamIndex < 0) {
            fprintf(stderr, "no video stream\n");
            avformat_close_input(&fmt);
            return 3;
        }
        AVStream *stream = fmt->streams[streamIndex];
        const AVCodec *codec = avcodec_find_decoder(stream->codecpar->codec_id);
        if (!codec) {
            fprintf(stderr, "decoder not found\n");
            avformat_close_input(&fmt);
            return 3;
        }
        AVCodecContext *ctx = avcodec_alloc_context3(codec);
        avcodec_parameters_to_context(ctx, stream->codecpar);
        if (avcodec_open2(ctx, codec, NULL) < 0) {
            fprintf(stderr, "decoder open failed\n");
            avcodec_free_context(&ctx);
            avformat_close_input(&fmt);
            return 3;
        }

        AVRational tb = stream->time_base;
        AVRational fr = stream->avg_frame_rate;
        double srcFps = (fr.num && fr.den) ? av_q2d(fr) : 30.0;
        if (srcFps <= 1 || srcFps > 240) srcFps = 30.0;

        int srcW = ctx->width, srcH = ctx->height;
        int dstW = outWidth;
        int dstH = (int)lround((double)srcH * outWidth / MAX(srcW, 1));
        if (dstH < 1) dstH = outWidth;

        struct SwsContext *sws = sws_getContext(srcW, srcH, ctx->pix_fmt,
                                                dstW, dstH, AV_PIX_FMT_BGRA,
                                                SWS_BILINEAR, NULL, NULL, NULL);
        if (!sws) {
            fprintf(stderr, "sws failed\n");
            avcodec_free_context(&ctx);
            avformat_close_input(&fmt);
            return 3;
        }

        NSMutableArray *frames = [NSMutableArray array];
        AVPacket *packet = av_packet_alloc();
        AVFrame *frame = av_frame_alloc();
        uint8_t *buffer = av_malloc((size_t)dstW * dstH * 4);
        double lastSaved = -1e9;
        double interval = 1.0 / MAX(outFps, 1);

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
                double pts = frame->pts == AV_NOPTS_VALUE ? lastSaved + interval
                                                          : frame->pts * av_q2d(tb);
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
                        [frames addObject:(__bridge id)cg];
                        CGImageRelease(cg);
                    }
                    CGContextRelease(bitmap);
                }
                av_frame_unref(frame);
            }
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
                if (cg) { [frames addObject:(__bridge id)cg]; CGImageRelease(cg); }
                CGContextRelease(bitmap);
            }
            av_frame_unref(frame);
        }

        av_free(buffer);
        av_frame_free(&frame);
        av_packet_free(&packet);
        sws_freeContext(sws);
        avcodec_free_context(&ctx);
        avformat_close_input(&fmt);

        if (!frames.count) {
            fprintf(stderr, "no frames decoded\n");
            return 4;
        }
        NSTimeInterval delay = 1.0 / MAX(outFps, 1);
        if (!WriteGIF(frames, delay, output)) {
            fprintf(stderr, "write failed\n");
            return 4;
        }
        printf("%s (%lu frames, %dx%d)\n", output.UTF8String, (unsigned long)frames.count, dstW, dstH);
        return 0;
    }
}
