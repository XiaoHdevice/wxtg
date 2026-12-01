#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface TGStickerVideoConverter : NSObject

/// Decodes a Telegram video sticker (.webm / VP9) and returns GIF bytes.
/// Returns nil when FFmpeg is unavailable or decoding fails.
+ (nullable NSData *)gifFromWebMData:(NSData *)data
                            maxWidth:(int)maxWidth
                                 fps:(int)fps;

/// Wraps a still image (webp/png/jpg) into a one-frame GIF.
+ (nullable NSData *)gifFromImageData:(NSData *)data maxWidth:(int)maxWidth;

@end

NS_ASSUME_NONNULL_END
