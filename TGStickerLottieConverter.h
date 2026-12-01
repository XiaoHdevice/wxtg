#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface TGStickerLottieConverter : NSObject
/// Renders a .tgs (gzipped Lottie JSON) into an animated GIF.
/// Returns nil on failure.
+ (nullable NSData *)gifFromTGSData:(NSData *)data
                           maxWidth:(int)maxWidth
                                fps:(int)fps;
@end

NS_ASSUME_NONNULL_END
