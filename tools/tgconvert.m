//
//  tgconvert — small converter-only CLI for Telegram sticker files.
//  Handles WebP/GIF/PNG/JPEG through ImageIO; shells out to ffmpeg for WebM;
//  unpacks .tgs and reports the Lottie renderer requirement.
//
//  Build: ./build_tgconvert.sh
//

#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <CoreGraphics/CoreGraphics.h>

static void usage(void) {
    fprintf(stderr,
        "usage: tgconvert <input> [options]\n"
        "  -o <path>        output path\n"
        "  -f <format>      gif | jpg | png  (default: gif for animated, jpg for static)\n"
        "  --thumb          make a 256px JPEG thumbnail\n"
        "  --max <px>       thumbnail max pixel (default 256)\n"
        "  --fps <n>        WebM -> GIF fps (default 30)\n"
        "  --keep           do not overwrite an existing output\n"
        "  --frames <dir>   assemble PNG frames in <dir> into a GIF\n"
        "\n"
        "supported: .webp .gif .png .jpg .jpeg .webm .tgs\n");
}

static NSData *ReadData(NSString *path) {
    return [NSData dataWithContentsOfFile:path];
}

static NSArray *LoadFrames(NSData *data, NSMutableArray<NSNumber *> *delays) {
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) return nil;
    size_t count = CGImageSourceGetCount(src);
    NSMutableArray *frames = [NSMutableArray array];
    for (size_t i = 0; i < count; i++) {
        CGImageRef cg = CGImageSourceCreateImageAtIndex(src, i, NULL);
        if (!cg) continue;
        [frames addObject:(__bridge id)cg];
        CGImageRelease(cg);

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
        [delays addObject:@(delay)];
    }
    CFRelease(src);
    return frames.count ? frames : nil;
}

static BOOL WriteGIF(NSArray *frames, NSArray<NSNumber *> *delays, NSString *path) {
    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)out,
                                                                  CFSTR("com.compuserve.gif"),
                                                                  frames.count, NULL);
    if (!dest) return NO;
    CGImageDestinationSetProperties(dest, (__bridge CFDictionaryRef)@{
        (NSString *)kCGImagePropertyGIFDictionary: @{(NSString *)kCGImagePropertyGIFLoopCount: @0}
    });
    for (NSUInteger i = 0; i < frames.count; i++) {
        double delay = MAX(delays[i].doubleValue, 0.04);
        CGImageDestinationAddImage(dest, (__bridge CGImageRef)frames[i], (__bridge CFDictionaryRef)@{
            (NSString *)kCGImagePropertyGIFDictionary: @{
                (NSString *)kCGImagePropertyGIFDelayTime: @(delay),
                (NSString *)kCGImagePropertyGIFUnclampedDelayTime: @(delay)
            }
        });
    }
    BOOL ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    if (!ok) return NO;
    return [out writeToFile:path atomically:YES];
}

static BOOL WriteImage(CGImageRef image, NSString *path, NSString *format) {
    CFStringRef type = CFSTR("public.jpeg");
    if ([format isEqualToString:@"png"]) type = CFSTR("public.png");
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:path], type, 1, NULL);
    if (!dest) return NO;
    NSDictionary *opts = [format isEqualToString:@"jpg"] ? @{(NSString *)kCGImageDestinationLossyCompressionQuality: @0.9} : nil;
    CGImageDestinationAddImage(dest, image, (__bridge CFDictionaryRef)opts);
    BOOL ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    return ok;
}

static CGImageRef CreateThumbnail(NSData *data, CGFloat maxPixel) {
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) return NULL;
    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)@{
        (NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (NSString *)kCGImageSourceThumbnailMaxPixelSize: @(maxPixel)
    });
    CFRelease(src);
    return cg;
}

static NSString *FindTool(NSString *name) {
    NSArray *paths = @[@"/opt/homebrew/bin", @"/usr/local/bin", @"/usr/bin", @"/bin"];
    for (NSString *dir in paths) {
        NSString *p = [dir stringByAppendingPathComponent:name];
        if ([[NSFileManager defaultManager] isExecutableFileAtPath:p]) return p;
    }
    return nil;
}

static int RunTask(NSString *tool, NSArray<NSString *> *args) {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:tool];
    task.arguments = args;
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) {
        fprintf(stderr, "launch failed: %s\n", error.localizedDescription.UTF8String);
        return 1;
    }
    [task waitUntilExit];
    return task.terminationStatus;
}

static int ConvertWebM(NSString *input, NSString *output, NSString *format, int fps, CGFloat maxPixel) {
    NSString *ffmpeg = FindTool(@"ffmpeg");
    if (!ffmpeg) {
        fprintf(stderr, "ffmpeg not found. Install it (brew install ffmpeg) or put a binary in /opt/homebrew/bin.\n");
        return 3;
    }
    NSMutableArray *args = [@[@"-y", @"-hide_banner", @"-loglevel", @"error", @"-i", input] mutableCopy];
    if ([format isEqualToString:@"gif"]) {
        NSString *filter = [NSString stringWithFormat:
            @"fps=%d,scale=%d:-1:flags=lanczos,split[s0][s1];[s0]palettegen[p];[s1][p]paletteuse",
            fps, (int)maxPixel];
        [args addObjectsFromArray:@[@"-vf", filter, @"-loop", @"0", output]];
    } else {
        [args addObjectsFromArray:@[@"-movflags", @"+faststart", output]];
    }
    return RunTask(ffmpeg, args);
}

static int ConvertTGS(NSString *input, NSString *output) {
    NSString *gzip = FindTool(@"gzip");
    if (!gzip) {
        fprintf(stderr, "gzip not found\n");
        return 3;
    }
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:gzip];
    task.arguments = @[@"-dc", input];
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) return 3;
    NSData *json = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    if (!json.length) {
        fprintf(stderr, "tgs decompress failed\n");
        return 4;
    }

    NSString *jsonPath = output.pathExtension.length ? output
                                                     : [output stringByAppendingPathExtension:@"json"];
    [json writeToFile:jsonPath atomically:YES];
    fprintf(stderr,
        "tgs is gzipped Lottie JSON, written to:\n  %s\n"
        "Rasterizing it needs a Lottie renderer. Options:\n"
        "  - rlottie / lottie2gif\n"
        "  - lottie-web + headless Chrome\n"
        "  - Telegram's own TGS renderer\n",
        jsonPath.UTF8String);
    return 5;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 2) { usage(); return 2; }

        if ([@(argv[1]) isEqualToString:@"--frames"]) {
            NSString *dir = argc > 2 ? @(argv[2]) : nil;
            NSString *out = nil;
            int fps = 30;
            for (int i = 3; i < argc; i++) {
                NSString *arg = @(argv[i]);
                if ([arg isEqualToString:@"-o"] && i + 1 < argc) out = @(argv[++i]);
                else if ([arg isEqualToString:@"--fps"] && i + 1 < argc) fps = atoi(argv[++i]);
            }
            if (!dir.length) { usage(); return 2; }
            NSArray *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
            names = [names filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSString *name, NSDictionary *bindings) {
                return [name.pathExtension.lowercaseString isEqualToString:@"png"];
            }]];
            names = [names sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
                return [a compare:b options:NSNumericSearch];
            }];
            if (!names.count) { fprintf(stderr, "no PNG frames in %s\n", dir.UTF8String); return 4; }
            NSMutableArray *frames = [NSMutableArray array];
            NSMutableArray<NSNumber *> *delays = [NSMutableArray array];
            for (NSString *name in names) {
                NSString *path = [dir stringByAppendingPathComponent:name];
                CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
                if (!src) continue;
                CGImageRef cg = CGImageSourceCreateImageAtIndex(src, 0, NULL);
                CFRelease(src);
                if (!cg) continue;
                [frames addObject:(__bridge id)cg];
                CGImageRelease(cg);
                [delays addObject:@(1.0 / MAX(fps, 1))];
            }
            NSString *path = out ?: [dir stringByAppendingPathExtension:@"gif"];
            BOOL ok = WriteGIF(frames, delays, path);
            if (!ok) { fprintf(stderr, "write failed\n"); return 4; }
            printf("%s\n", path.UTF8String);
            return 0;
        }

        NSString *input = @(argv[1]);
        NSString *output = nil;
        NSString *format = nil;
        BOOL thumb = NO;
        CGFloat maxPixel = 256;
        int fps = 30;
        BOOL keep = NO;

        for (int i = 2; i < argc; i++) {
            NSString *arg = @(argv[i]);
            if ([arg isEqualToString:@"-o"] && i + 1 < argc) output = @(argv[++i]);
            else if ([arg isEqualToString:@"-f"] && i + 1 < argc) format = @(argv[++i]).lowercaseString;
            else if ([arg isEqualToString:@"--thumb"]) thumb = YES;
            else if ([arg isEqualToString:@"--max"] && i + 1 < argc) maxPixel = atof(argv[++i]);
            else if ([arg isEqualToString:@"--fps"] && i + 1 < argc) fps = atoi(argv[++i]);
            else if ([arg isEqualToString:@"--keep"]) keep = YES;
            else { usage(); return 2; }
        }

        NSString *ext = input.pathExtension.lowercaseString;
        NSData *data = ReadData(input);
        if (!data.length) {
            fprintf(stderr, "cannot read %s\n", input.UTF8String);
            return 1;
        }

        if (thumb) {
            CGImageRef cg = CreateThumbnail(data, maxPixel);
            if (!cg) { fprintf(stderr, "thumbnail failed\n"); return 4; }
            NSString *out = output ?: [[input stringByDeletingPathExtension] stringByAppendingPathExtension:@"jpg"];
            BOOL ok = WriteImage(cg, out, @"jpg");
            CGImageRelease(cg);
            if (!ok) { fprintf(stderr, "write failed\n"); return 4; }
            printf("%s\n", out.UTF8String);
            return 0;
        }

        if ([ext isEqualToString:@"tgs"]) {
            return ConvertTGS(input, output ?: [[input stringByDeletingPathExtension] stringByAppendingPathExtension:@"json"]);
        }

        if ([ext isEqualToString:@"webm"] || [ext isEqualToString:@"mp4"] || [ext isEqualToString:@"mov"]) {
            NSString *fmt = format ?: @"gif";
            NSString *out = output ?: [[input stringByDeletingPathExtension] stringByAppendingPathExtension:fmt];
            if (keep && [[NSFileManager defaultManager] fileExistsAtPath:out]) return 0;
            int rc = ConvertWebM(input, out, fmt, fps, maxPixel);
            if (rc == 0) printf("%s\n", out.UTF8String);
            return rc;
        }

        NSMutableArray<NSNumber *> *delays = [NSMutableArray array];
        NSArray *frames = LoadFrames(data, delays);
        if (!frames) { fprintf(stderr, "decode failed\n"); return 4; }

        BOOL animated = frames.count > 1;
        NSString *fmt = format ?: (animated ? @"gif" : @"jpg");
        NSString *out = output ?: [[input stringByDeletingPathExtension]
                                    stringByAppendingPathExtension:([fmt isEqualToString:@"jpg"] ? @"jpg" : fmt)];
        if (keep && [[NSFileManager defaultManager] fileExistsAtPath:out]) return 0;

        BOOL ok = NO;
        if ([fmt isEqualToString:@"gif"]) {
            ok = WriteGIF(frames, delays, out);
        } else {
            ok = WriteImage((__bridge CGImageRef)frames.firstObject, out, fmt);
        }
        if (!ok) { fprintf(stderr, "write failed\n"); return 4; }
        printf("%s\n", out.UTF8String);
        return 0;
    }
}
