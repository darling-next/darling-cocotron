/* Real guest, two-process remote-layer pixels and capability lifetime. */
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <ImageIO/CGImageSource.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <servers/bootstrap.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

extern char **environ;
#define CHECK(condition) do { if (!(condition)) { \
    fprintf(stderr, "remote layer failure line %d: %s\n", __LINE__, #condition); \
    exit(1); } } while (0)

typedef struct { uint32_t identifier; unsigned stage; } Report;

static void recordImages(void) {
    for (uint32_t i = 0; i < _dyld_image_count(); ++i) {
        const char *name = _dyld_get_image_name(i);
        if (!strstr(name, "QuartzCore.framework") && !strstr(name, "Onyx2D"))
            continue;
        const struct mach_header *header = _dyld_get_image_header(i);
        size_t size = header->magic == MH_MAGIC_64 ?
            sizeof(struct mach_header_64) : sizeof(struct mach_header);
        const unsigned char *cursor = (const unsigned char *)header + size;
        const unsigned char *end = cursor + header->sizeofcmds;
        for (uint32_t n = 0; n < header->ncmds &&
             cursor + sizeof(struct load_command) <= end; ++n) {
            const struct load_command *command = (const struct load_command *)cursor;
            if (command->cmdsize < sizeof(*command) || command->cmdsize > (size_t)(end - cursor))
                break;
            if (command->cmd == LC_UUID && command->cmdsize >= sizeof(struct uuid_command)) {
                const struct uuid_command *uuid = (const struct uuid_command *)command;
                printf("REMOTE_LAYER_IMAGE pid=%d path=%s uuid=", getpid(), name);
                for (unsigned b = 0; b < sizeof(uuid->uuid); ++b)
                    printf("%02x", uuid->uuid[b]);
                putchar('\n');
            }
            cursor += command->cmdsize;
        }
    }
    fflush(stdout);
}

static void transfer(int fd, void *bytes, size_t length, BOOL writing) {
    unsigned char *position = bytes;
    while (length) {
        ssize_t count = writing ? write(fd, position, length) : read(fd, position, length);
        CHECK(count > 0);
        position += count;
        length -= (size_t)count;
    }
}

static void sendReport(int fd, CARemoteLayerClient *client, unsigned stage) {
    Report report = { [client clientId], stage };
    transfer(fd, &report, sizeof(report), YES);
}

static void receiveCommand(int fd, char expected) {
    char actual;
    transfer(fd, &actual, 1, NO);
    CHECK(actual == expected);
}

static CGImageRef solidImage(unsigned char red, unsigned char green, unsigned char blue) {
    unsigned char pixels[4 * 4 * 4];
    for (unsigned i = 0; i < sizeof(pixels); i += 4) {
        pixels[i] = red; pixels[i + 1] = green; pixels[i + 2] = blue; pixels[i + 3] = 255;
    }
    CFDataRef data = CFDataCreate(NULL, pixels, sizeof(pixels));
    CGDataProviderRef provider = CGDataProviderCreateWithCFData(data);
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGImageRef image = CGImageCreate(4, 4, 8, 32, 16, space,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big, provider, NULL, false,
        kCGRenderingIntentDefault);
    CGColorSpaceRelease(space);
    CGDataProviderRelease(provider);
    CFRelease(data);
    CHECK(image != NULL);
    return image;
}

static void setColor(CALayer *layer, unsigned char red, unsigned char green, unsigned char blue) {
    CGImageRef image = solidImage(red, green, blue);
    layer.contents = (id)image;
    CGImageRelease(image);
}

static CGImageRef decodedRedImage(void) {
    /* A real 2x2 RGBA PNG, not a raw provider disguised as encoded data. */
    static const unsigned char png[] = {
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
        0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x02,
        0x08, 0x06, 0x00, 0x00, 0x00, 0x72, 0xb6, 0x0d,
        0x24, 0x00, 0x00, 0x00, 0x11, 0x49, 0x44, 0x41,
        0x54, 0x78, 0x9c, 0x63, 0xf8, 0xcf, 0xc0, 0xf0,
        0x1f, 0x84, 0x19, 0x60, 0x0c, 0x00, 0x47, 0xca,
        0x07, 0xf9, 0x67, 0x59, 0x6e, 0xb7, 0x00, 0x00,
        0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42,
        0x60, 0x82
    };
    CFDataRef data = CFDataCreate(NULL, png, sizeof(png));
    CGImageSourceRef source = CGImageSourceCreateWithData(data, NULL);
    CHECK(source != NULL);
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    CFRelease(source);
    CFRelease(data);
    CHECK(image != NULL);
    return image;
}

static CGContextRef bitmap(unsigned char *pixels, size_t width, size_t height) {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels, width, height, 8, width * 4, space,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    CHECK(context != NULL);
    return context;
}

static BOOL uniformPixels(const char *label, const unsigned char *pixels, size_t length,
                          unsigned red, unsigned green, unsigned blue, unsigned alpha) {
    for (size_t i = 0; i < length; i += 4) {
        if (pixels[i] != red || pixels[i + 1] != green ||
            pixels[i + 2] != blue || pixels[i + 3] != alpha) {
            fprintf(stderr, "%s pixel %zu: %u,%u,%u,%u expected %u,%u,%u,%u\n",
                label, i / 4, pixels[i], pixels[i + 1], pixels[i + 2], pixels[i + 3],
                red, green, blue, alpha);
            return NO;
        }
    }
    return YES;
}

static CGImageRef packedImage(void) {
    /* The fourth provider byte is not part of the three-byte image row. */
    const unsigned char rgb[] = {25, 100, 200, 77};
    CFDataRef data = CFDataCreate(NULL, rgb, sizeof(rgb));
    CGDataProviderRef provider = CGDataProviderCreateWithCFData(data);
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGImageRef image = CGImageCreate(1, 1, 8, 24, 3, space, kCGImageAlphaNone,
                                   provider, NULL, false, kCGRenderingIntentDefault);
    CGColorSpaceRelease(space);
    CGDataProviderRelease(provider);
    CFRelease(data);
    CHECK(image != NULL);
    return image;
}

static BOOL bitmapOperations(void) {
    struct BlendCase {
        CGBlendMode mode;
        CGFloat alpha;
        unsigned char rgba[4];
    };
    const struct BlendCase cases[] = {
        {kCGBlendModeNormal, 0,   {0, 255, 0, 255}},
        {kCGBlendModeNormal, 0.5, {128, 127, 0, 255}},
        {kCGBlendModeNormal, 1,   {255, 0, 0, 255}},
        {kCGBlendModeCopy,   0,   {0, 0, 0, 0}},
        {kCGBlendModeCopy,   0.5, {128, 0, 0, 128}},
        {kCGBlendModeCopy,   1,   {255, 0, 0, 255}},
        {kCGBlendModeClear,  0,   {0, 0, 0, 0}},
        {kCGBlendModeClear,  0.5, {0, 0, 0, 0}},
        {kCGBlendModeClear,  1,   {0, 0, 0, 0}}
    };
    BOOL valid = YES;
    unsigned char pixels[256];
    CGImageRef image = solidImage(255, 0, 0);
    for (unsigned n = 0; n < sizeof(cases) / sizeof(cases[0]); ++n) {
        for (unsigned i = 0; i < sizeof(pixels); i += 4) {
            pixels[i] = 0; pixels[i + 1] = 255; pixels[i + 2] = 0; pixels[i + 3] = 255;
        }
        CGContextRef context = bitmap(pixels, 8, 8);
        CGContextSetAlpha(context, cases[n].alpha);
        CGContextSetBlendMode(context, cases[n].mode);
        CGContextDrawImage(context, CGRectMake(0, 0, 8, 8), image);
        CGContextRelease(context);
        char label[64];
        snprintf(label, sizeof(label), "bitmap blend=%d alpha=%g", cases[n].mode,
                 (double)cases[n].alpha);
        const unsigned char *rgba = cases[n].rgba;
        valid &= uniformPixels(label, pixels, sizeof(pixels), rgba[0], rgba[1], rgba[2], rgba[3]);
    }
    CGImageRelease(image);

    memset(pixels, 0, sizeof(pixels));
    CGContextRef context = bitmap(pixels, 8, 8);
    CGContextSetRGBFillColor(context, 1, 0, 0, 0.5);
    CGContextSetAlpha(context, 0.5);
    CGContextFillRect(context, CGRectMake(0, 0, 8, 8));
    CGContextRelease(context);
    valid &= uniformPixels("fill alpha multiplied by global alpha", pixels, sizeof(pixels), 64, 0, 0, 64);

    memset(pixels, 0, sizeof(pixels));
    context = bitmap(pixels, 8, 8);
    image = packedImage();
    CGContextDrawImage(context, CGRectMake(0, 0, 8, 8), image);
    CGContextRelease(context);
    valid &= uniformPixels("packed RGB24", pixels, sizeof(pixels), 25, 100, 200, 255);
    for (unsigned order = 1; order <= 4; ++order) {
        CGImageRef invalid = CGImageCreate(1, 1, 8, 24, 3, CGImageGetColorSpace(image),
            kCGImageAlphaNone | (order << 12), CGImageGetDataProvider(image),
            NULL, false, kCGRenderingIntentDefault);
        if (invalid) {
            fprintf(stderr, "packed RGB24 accepted invalid byte order %u\n", order);
            valid = NO;
            CGImageRelease(invalid);
        }
    }
    CGImageRelease(image);

    for (unsigned gray = 0; gray < 2; ++gray) {
        CGColorSpaceRef space = gray ? CGColorSpaceCreateDeviceGray() :
                                      CGColorSpaceCreateDeviceRGB();
        memset(pixels, 255, sizeof(pixels));
        if (!gray)
            for (unsigned i = 0; i < sizeof(pixels); i += 4) {
                pixels[i] = pixels[i + 2] = pixels[i + 3] = 0;
            }
        context = CGBitmapContextCreate(pixels, 8, 8, 8, gray ? 8 : 32, space,
            gray ? kCGImageAlphaNone : kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
        CHECK(context != NULL);
        CHECK(CGBitmapContextGetBitsPerPixel(context) == (gray ? 8 : 32));
        CGColorSpaceRelease(space);
        CGContextTranslateCTM(context, 2, 2);
        CGContextScaleCTM(context, 2, 2);
        CGContextSetAlpha(context, 0.5);
        CGContextBeginTransparencyLayer(context, NULL);
        if (gray)
            CGContextSetGrayFillColor(context, 0, 1);
        else
            CGContextSetRGBFillColor(context, 1, 0, 0, 1);
        CGContextFillRect(context, CGRectMake(0, 0, 2, 2));
        CGContextEndTransparencyLayer(context);
        CGContextRelease(context);
        for (unsigned y = 0; y < 8; ++y)
            for (unsigned x = 0; x < 8; ++x) {
                BOOL inside = x >= 2 && x < 6 && y >= 2 && y < 6;
                unsigned i = (y * 8 + x) * (gray ? 1 : 4);
                BOOL correct = gray ? pixels[i] == (inside ? 127 : 255) :
                    pixels[i] == (inside ? 128 : 0) &&
                    pixels[i + 1] == (inside ? 127 : 255) && pixels[i + 2] == 0;
                if (!correct) {
                    fprintf(stderr, "transformed opaque group gray=%u pixel(%u,%u)=%u,%u,%u\n",
                            gray, x, y, pixels[i], gray ? 0 : pixels[i + 1],
                            gray ? 0 : pixels[i + 2]);
                    valid = NO;
                }
            }
    }

    for (unsigned grouped = 0; grouped < 2; ++grouped) {
        float components[8 * 8 * 4];
        for (unsigned i = 0; i < sizeof(components) / sizeof(components[0]); i += 4) {
            components[i] = components[i + 2] = 0;
            components[i + 1] = components[i + 3] = 1;
        }
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        context = CGBitmapContextCreate(components, 8, 8, 32, 8 * 4 * sizeof(float), space,
            kCGImageAlphaPremultipliedLast | kCGBitmapFloatComponents | kCGBitmapByteOrder32Little);
        CHECK(context != NULL);
        CHECK(CGBitmapContextGetBitsPerPixel(context) == 128);
        CGColorSpaceRelease(space);
        CGContextSetRGBFillColor(context, 0.25, 0, 0, 1);
        CGContextSetAlpha(context, 0.5);
        if (grouped)
            CGContextBeginTransparencyLayer(context, NULL);
        CGContextFillRect(context, CGRectMake(0, 0, 8, 8));
        if (grouped)
            CGContextEndTransparencyLayer(context);
        CGContextRelease(context);
        const float expected[] = {0.125f, 0.5f, 0, 1};
        for (unsigned i = 0; i < sizeof(components) / sizeof(components[0]); ++i)
            if (!isfinite(components[i]) || fabsf(components[i] - expected[i % 4]) > 0.000001f) {
                fprintf(stderr, "float group=%u component %u: %g expected %g\n",
                        grouped, i, components[i], expected[i % 4]);
                valid = NO;
                break;
            }
    }

    CGFontRef font = CGFontCreateWithFontName(CFSTR("Helvetica"));
    CHECK(font != NULL);
    CGGlyph glyph = CGFontGetGlyphWithGlyphName(font, CFSTR("A"));
    CHECK(glyph != 0);
    unsigned char text[3][32 * 32 * 4] = {{0}};
    for (unsigned n = 0; n < 3; ++n) {
        if (n == 2)
            for (unsigned i = 0; i < sizeof(text[n]); i += 4)
                text[n][i + 1] = text[n][i + 3] = 255;
        context = bitmap(text[n], 32, 32);
        CGContextSetFont(context, font);
        CGContextSetFontSize(context, 24);
        CGContextSetTextMatrix(context, CGAffineTransformIdentity);
        CGContextSetTextDrawingMode(context, kCGTextFill);
        CGContextSetRGBFillColor(context, 1, n == 2 ? 0 : 1, n == 2 ? 0 : 1, 1);
        CGContextSetAlpha(context, n == 1 ? 0.5 : 1);
        if (n == 2)
            CGContextSetBlendMode(context, kCGBlendModeMultiply);
        CGContextShowGlyphsAtPoint(context, 2, 4, &glyph, 1);
        CGContextRelease(context);
    }
    CGFontRelease(font);
    BOOL opaqueGlyphPixel = NO, textValid = YES;
    for (unsigned i = 0; i < sizeof(text[0]); i += 4) {
        if (text[0][i + 3] == 255)
            opaqueGlyphPixel = YES;
        for (unsigned c = 0; c < 4; ++c)
            if (text[0][i + c] != text[0][i + 3] ||
                text[1][i + c] != text[1][i + 3] ||
                abs((int)text[1][i + c] * 2 - text[0][i + c]) > 2)
                textValid = NO;
        if (text[2][i] != 0 || text[2][i + 2] != 0 || text[2][i + 3] != 255 ||
            abs((int)text[2][i + 1] - (255 - text[0][i + 3])) > 1)
            textValid = NO;
    }
    if (!opaqueGlyphPixel || !textValid) {
        fprintf(stderr, "glyph alpha scaling failed: opaque=%d proportional=%d\n",
                opaqueGlyphPixel, textValid);
        valid = NO;
    }
    return valid;
}

static void pixelsForLayer(CALayer *layer, unsigned char pixels[256]) {
    memset(pixels, 0, 256);
    CGContextRef context = bitmap(pixels, 8, 8);
    [layer renderInContext:context];
    CGContextRelease(context);
}

static void checkScene(CALayer *host, BOOL changed) {
    unsigned char pixels[256];
    pixelsForLayer(host, pixels);
    unsigned blue = 0;
    for (unsigned y = 0; y < 8; ++y) for (unsigned x = 0; x < 8; ++x) {
        const unsigned char *pixel = pixels + (y * 8 + x) * 4;
        if (pixel[3] != 255) {
            CGRect bounds = host.bounds;
            fprintf(stderr, "%s bounds=%gx%g opacity=%g kvc-opacity=%g "
                    "pixel(%u,%u)=%u,%u,%u,%u\n",
                    [NSStringFromClass([host class]) UTF8String],
                    (double)bounds.size.width, (double)bounds.size.height,
                    (double)host.opacity, [[host valueForKey:@"opacity"] doubleValue],
                    x, y, pixel[0], pixel[1], pixel[2], pixel[3]);
        }
        CHECK(pixel[3] == 255);
        if (pixel[2] == 255) {
            CHECK(pixel[0] == 0 && pixel[1] == 0);
            CHECK(x == (changed ? 4 : 2) || x == (changed ? 5 : 3));
            ++blue;
        } else {
            CHECK(pixel[2] == 0);
            CHECK(pixel[0] == (changed ? 0 : 255));
            CHECK(pixel[1] == (changed ? 255 : 0));
        }
    }
    CHECK(blue == 4);
}

static BOOL emptyScene(CALayer *host) {
    unsigned char pixels[256];
    pixelsForLayer(host, pixels);
    for (unsigned i = 0; i < sizeof(pixels); ++i)
        if (pixels[i]) return NO;
    return YES;
}

static int clientProcess(const char *service, int commands, int reports) {
    mach_port_t server = MACH_PORT_NULL;
    CHECK(bootstrap_look_up(bootstrap_port, (char *)service, &server) == KERN_SUCCESS);
    CARemoteLayerClient *client = [[CARemoteLayerClient alloc] initWithServerPort:server];
    mach_port_deallocate(mach_task_self(), server);
    CHECK(client && client.clientId);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    CALayer *root = [CALayer layer];
    root.frame = CGRectMake(0, 0, 8, 8);
    setColor(root, 255, 0, 0);
    CALayer *child = [CALayer layer];
    child.frame = CGRectMake(2, 2, 2, 2);
    setColor(child, 0, 0, 255);
    [root addSublayer:child];
    client.layer = root;
    [CATransaction commit];
    CHECK(client.layer == root);
    sendReport(reports, client, 1);

    receiveCommand(commands, 'u');
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    setColor(root, 0, 255, 0);
    child.frame = CGRectMake(4, 4, 2, 2);
    [CATransaction commit];
    sendReport(reports, client, 2);

    receiveCommand(commands, 'e');
    client.layer = nil;
    [CATransaction flush];
    sendReport(reports, client, 3);
    receiveCommand(commands, 'r');
    client.layer = root;
    [CATransaction flush];
    sendReport(reports, client, 4);
    receiveCommand(commands, 'i');
    uint32_t oldId = client.clientId;
    [client invalidate];
    [client invalidate];
    sendReport(reports, client, 5);
    [client release];

    CHECK(bootstrap_look_up(bootstrap_port, (char *)service, &server) == KERN_SUCCESS);
    client = [[CARemoteLayerClient alloc] initWithServerPort:server];
    mach_port_deallocate(mach_task_self(), server);
    CHECK(client && client.clientId && client.clientId != oldId);
    client.layer = root;
    [CATransaction flush];
    sendReport(reports, client, 6);
    receiveCommand(commands, 'd');
    /* Deliberately do not invalidate or run Objective-C destructors. */
    _exit(0);
}

static Report receiveReport(int fd, unsigned stage) {
    Report report;
    transfer(fd, &report, sizeof(report), NO);
    CHECK(report.stage == stage && report.identifier);
    return report;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        recordImages();
        if (argc == 5 && strcmp(argv[1], "--client") == 0)
            return clientProcess(argv[2], atoi(argv[3]), atoi(argv[4]));
        CHECK(argc == 1);
        BOOL bitmapValid = bitmapOperations();
        CHECK([[CARemoteLayerClient alloc] initWithServerPort:MACH_PORT_NULL] == nil);
        CARemoteLayerServer *server = [CARemoteLayerServer sharedServer];
        CHECK(server && server.serverPort);
        mach_port_type_t type = 0;
        CHECK(mach_port_type(mach_task_self(), server.serverPort, &type) == KERN_SUCCESS);
        CHECK((type & (MACH_PORT_TYPE_SEND | MACH_PORT_TYPE_RECEIVE)) ==
              (MACH_PORT_TYPE_SEND | MACH_PORT_TYPE_RECEIVE));

        /* Same-process publishing must not deadlock on transaction ownership,
         * including retirement of the previous multi-layer scene. */
        CARemoteLayerClient *local = [[CARemoteLayerClient alloc] initWithServerPort:server.serverPort];
        CHECK(local);
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        CALayer *root = [CALayer layer];
        root.frame = CGRectMake(0, 0, 8, 8);
        setColor(root, 255, 0, 0);
        CALayer *child = [CALayer layer];
        child.frame = CGRectMake(2, 2, 2, 2);
        setColor(child, 0, 0, 255);
        [root addSublayer:child];
        local.layer = root;
        [CATransaction commit];
        checkScene(root, NO);
        CALayer *localHost = [CALayer layerWithRemoteClientId:local.clientId];
        checkScene(localHost, NO);

        /* Native float ABI plus nested, translated transparency groups. */
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        CALayer *grandchild = [CALayer layer];
        grandchild.frame = CGRectMake(0, 0, 1, 1);
        setColor(grandchild, 0, 255, 0);
        [child addSublayer:grandchild];
        root.opacity = 0.5f;
        child.opacity = 0.5f;
        [CATransaction commit];
        [CATransaction flush];
        CHECK(root.opacity == 0.5f && child.opacity == 0.5f);
        unsigned char grouped[256];
        pixelsForLayer(localHost, grouped);
        unsigned mixedBlue = 0, mixedGreen = 0;
        for (unsigned i = 0; i < sizeof(grouped); i += 4) {
            const unsigned char *pixel = grouped + i;
            CHECK(pixel[3] == 128);
            if (pixel[1] || pixel[2]) {
                CHECK((i / 4) % 8 == 2 || (i / 4) % 8 == 3);
                CHECK(pixel[0] == 64);
                if (pixel[1]) {
                    CHECK(pixel[1] == 64 && pixel[2] == 0);
                    ++mixedGreen;
                } else {
                    CHECK(pixel[2] == 64);
                    ++mixedBlue;
                }
            } else CHECK(pixel[0] == 128);
        }
        CHECK(mixedBlue == 3 && mixedGreen == 1);
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [grandchild removeFromSuperlayer];
        root.opacity = 1;
        child.opacity = 1;
        [CATransaction commit];
        [CATransaction flush];
        checkScene(localHost, NO);

        /* A rejected update must leave the last acknowledged scene intact. */
        child.contents = (id)@"not an image";
        BOOL rejected = NO;
        @try { [CATransaction flush]; }
        @catch (NSException *exception) { rejected = YES; }
        CHECK(rejected);
        checkScene(localHost, NO);
        setColor(child, 0, 0, 255);
        [CATransaction flush];
        checkScene(localHost, NO);

        CGImageRef decoded = decodedRedImage();
        child.contents = (id)decoded;
        CGImageRelease(decoded);
        [CATransaction flush];
        unsigned char decodedPixels[256];
        pixelsForLayer(localHost, decodedPixels);
        for (unsigned i = 0; i < sizeof(decodedPixels); i += 4)
            CHECK(decodedPixels[i] == 255 && decodedPixels[i + 1] == 0 &&
                  decodedPixels[i + 2] == 0 && decodedPixels[i + 3] == 255);
        setColor(child, 0, 0, 255);
        [CATransaction flush];
        checkScene(localHost, NO);

        CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
        fade.fromValue = @0.0;
        fade.toValue = @1.0;
        fade.beginTime = CACurrentMediaTime() - 50;
        fade.duration = 100;
        fade.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
        [root addAnimation:fade forKey:@"opacity"];
        [CATransaction flush];
        unsigned char animated[256];
        pixelsForLayer(localHost, animated);
        CHECK(animated[3] >= 110 && animated[3] <= 155);
        CHECK(animated[0] == animated[3] && animated[1] == 0 && animated[2] == 0);
        [root removeAnimationForKey:@"opacity"];
        [CATransaction flush];
        checkScene(localHost, NO);

        /* Promoting a descendant must detach its old parent and preserve
         * dirty propagation after that old tree is subsequently mutated. */
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        local.layer = child;
        child.frame = CGRectMake(0, 0, 8, 8);
        root.sublayers = nil;
        setColor(child, 0, 255, 0);
        [CATransaction commit];
        [CATransaction flush];
        unsigned char promoted[256];
        pixelsForLayer(localHost, promoted);
        CHECK(uniformPixels("promoted root", promoted, sizeof(promoted), 0, 255, 0, 255));
        [child removeFromSuperlayer]; // A root has no parent to detach.
        CGImageRef packed = packedImage();
        child.contents = (id)packed;
        CGImageRelease(packed);
        [CATransaction flush];
        pixelsForLayer(localHost, promoted);
        CHECK(uniformPixels("updated packed root", promoted, sizeof(promoted), 25, 100, 200, 255));
        local.layer = nil;
        [CATransaction flush];
        CHECK(emptyScene(localHost));
        [local invalidate];
        [local release];

        char service[128];
        snprintf(service, sizeof(service), "org.darling.remote-layer.%d", getpid());
        CHECK(bootstrap_register(bootstrap_port, service, server.serverPort) == KERN_SUCCESS);
        int commands[2], reports[2];
        CHECK(pipe(commands) == 0 && pipe(reports) == 0);
        char commandFD[16], reportFD[16];
        snprintf(commandFD, sizeof(commandFD), "%d", commands[0]);
        snprintf(reportFD, sizeof(reportFD), "%d", reports[1]);
        char *arguments[] = { argv[0], "--client", service, commandFD, reportFD, NULL };
        posix_spawn_file_actions_t actions;
        CHECK(posix_spawn_file_actions_init(&actions) == 0);
        CHECK(posix_spawn_file_actions_addclose(&actions, commands[1]) == 0);
        CHECK(posix_spawn_file_actions_addclose(&actions, reports[0]) == 0);
        pid_t childPID;
        CHECK(posix_spawn(&childPID, argv[0], &actions, NULL, arguments, environ) == 0);
        posix_spawn_file_actions_destroy(&actions);
        close(commands[0]); close(reports[1]);
        Report first = receiveReport(reports[0], 1);
        CALayer *host = [CALayer layerWithRemoteClientId:first.identifier];
        checkScene(host, NO);
        char command = 'u'; transfer(commands[1], &command, 1, YES);
        CHECK(receiveReport(reports[0], 2).identifier == first.identifier);
        checkScene(host, YES);
        command = 'e'; transfer(commands[1], &command, 1, YES);
        receiveReport(reports[0], 3);
        CHECK(emptyScene(host));
        command = 'r'; transfer(commands[1], &command, 1, YES);
        receiveReport(reports[0], 4);
        checkScene(host, YES);
        command = 'i'; transfer(commands[1], &command, 1, YES);
        receiveReport(reports[0], 5);
        CHECK(emptyScene(host));
        Report second = receiveReport(reports[0], 6);
        CHECK(second.identifier != first.identifier);
        CALayer *deathHost = [CALayer layerWithRemoteClientId:second.identifier];
        checkScene(deathHost, YES);
        CHECK(emptyScene(host));
        command = 'd'; transfer(commands[1], &command, 1, YES);
        int status;
        CHECK(waitpid(childPID, &status, 0) == childPID);
        CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0);
        close(commands[1]); close(reports[0]);
        BOOL retired = NO;
        for (unsigned i = 0; i < 100; ++i) {
            if (emptyScene(deathHost)) { retired = YES; break; }
            usleep(10000);
        }
        CHECK(retired);
        /* The shared server's active bootstrap registration lives until process exit. */
        CHECK(bitmapValid);
        puts("REMOTE_LAYER_PIXELS_AND_LIFETIME=PASS");
    }
    return 0;
}
