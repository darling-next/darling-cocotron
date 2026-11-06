/*
 * Darling's source-built remote layer transport: scene codec.
 *
 * This is NOT Apple's QuartzCore wire format.  It serialises the CALayer state
 * that Darling's local renderer actually consumes, and rebuilds that state in
 * the receiving process:
 *
 *   - layer geometry (anchorPoint, position, bounds), opacity, opaque,
 *     transform/sublayerTransform and minification/magnification filters;
 *   - sublayer ordering, recursively;
 *   - CABasicAnimation records with scalar/point/rect from/to/by values, which
 *     are the only animal the local renderer interpolates;
 *   - CGImage contents as their genuine pixel bytes plus the metadata needed to
 *     recreate an equivalent CGImage (dimensions, bpc/bpp, stride, bitmapInfo,
 *     rendering intent, interpolation, mask flag, colour-space model).  Images
 *     that are not directly pixel-backed (decoder-backed storage or a custom
 *     decode array) are first rasterised through the real CoreGraphics bitmap
 *     path into premultiplied RGBA8, so the transported bytes are genuine
 *     pixels; raw images are transported without any extra copy.
 *
 * Things this codec deliberately rejects instead of fabricating:
 *
 *   - CALayerHost nested inside a published scene.  A host's context id is
 *     local to the source render server; carrying it to a different server
 *     would alias an unrelated context (or itself), which is worse than an
 *     explicit failure.  Host rendering of ordinary remote roots (hosts created
 *     and resolved inside one server) is unaffected.
 *   - stage-manager/IOSurface contents: this QuartzCore has no IOSurface
 *     contents path at all; CARenderer treats contents as a CGImageRef.  There
 *     is no in-tree API that can read an IOSurface as pixels, so such contents
 *     are an explicit error rather than a silently dropped/black layer.
 *   - CAMetalLayer (including CAMetalLayerInternal): its pixels live in a GL
 *     texture owned by the local render process, not in contents, and a scene
 *     snapshot cannot carry that texture.
 *   - custom -_copyHostedLayer implementations: their semantics cannot be
 *     reproduced without executing client code.
 *   - non-CABasicAnimation animations and NSValue scalar kinds other than
 *     CGFloat/CGPoint/CGRect.
 *   - named/ICC colour-space identity: Onyx2D exposes the colour-space model
 *     and component count but no name/ICC accessor, so the model is preserved
 *     and unsupported models (indexed/pattern/DeviceN) are rejected.
 *
 * The encoding is deterministic, explicitly little-endian, size-bounded and
 * strictly validated.  A nil root encodes as a distinct, valid empty scene.
 * The decoder never executes client code, never deserialises class names and
 * never calls CATransaction or a CALayer setter, so it is safe on the shared
 * server thread: no implicit transaction is created and no transaction lock is
 * taken.  Decoded layers keep _context and _remoteContext nil, so their
 * deallocation never touches the transaction lock either.
 */

#import <Foundation/Foundation.h>
#import <CoreGraphics/CGBitmapContext.h>
#import <CoreGraphics/CGColorSpace.h>
#import <CoreGraphics/CGContext.h>
#import <CoreGraphics/CGDataProvider.h>
#import <CoreGraphics/CGImage.h>
#import <QuartzCore/CAAnimation.h>
#import <QuartzCore/CALayer.h>
#import <QuartzCore/CALayerHost.h>
#import <QuartzCore/CAMediaTimingFunction.h>
#import "CARemoteLayerInternal.h"
#import <objc/runtime.h>

#include <stdarg.h>
#include <stdlib.h>
#include <string.h>

/*
 * CoreGraphics' bridged typedefs declare `struct O2Image` / `struct
 * O2DataProvider`, while Onyx2D declares classes with those same names.  In
 * Objective-C (which CGImage.m uses) those are separate namespaces, but in
 * Objective-C++ they collide, so the Onyx2D class headers cannot be imported
 * here.  The only Onyx2D entry point this file needs is the decoder query; its
 * ABI is a plain pointer return.
 */
extern "C" void *O2ImageGetImageDecoder(CGImageRef image);

/* The provider object behind a CGDataProviderRef, without importing Onyx2D. */
@protocol CARemoteSceneProviderData
- (BOOL)isDirectAccess;
- (NSData *)data;
@end

#pragma mark - Bounds and format constants

enum {
    /* 'QCRS' */
    kCARemoteSceneMagic = 0x51435253,
    kCARemoteSceneVersion = 1,
    kCARemoteSceneHeaderSize = 20,
    kCARemoteSceneFlagRootPresent = 1,

    kCARemoteSceneMaxDepth = 64,
    kCARemoteSceneMaxLayers = 65536,
    kCARemoteSceneMaxAnimationsPerLayer = 1024,
    kCARemoteSceneMaxStringBytes = 4096,
    kCARemoteSceneMaxImageDimension = 32768,
    kCARemoteSceneMaxBytesPerRow = 1024 * 1024,

    /* Smallest legal layer/animation records, used to bound counts before any
     * allocation happens. */
    kCARemoteLayerMinimumEncodedBytes = 341,
    kCARemoteAnimationMinimumEncodedBytes = 61,
};

/* Matches the transport's out-of-line scene bound. */
static const NSUInteger kCARemoteSceneMaxBytes = (NSUInteger)256 * 1024 * 1024;

enum {
    kCARemoteLayerFlagOpaque = 1u << 0,
    kCARemoteLayerFlagHasMinificationFilter = 1u << 1,
    kCARemoteLayerFlagHasMagnificationFilter = 1u << 2,
    kCARemoteLayerFlagKnownMask = 0x7u,
};

enum {
    kCARemoteContentsNone = 0,
    kCARemoteContentsImage = 1,
};

enum {
    kCARemoteImageFlagMask = 1u << 0,
    kCARemoteImageFlagInterpolate = 1u << 1,
    kCARemoteImageFlagKnownMask = 0x3u,
};

enum {
    kCARemoteValueNone = 0,
    kCARemoteValueScalar = 1,
    kCARemoteValuePoint = 2,
    kCARemoteValueRect = 3,
};

enum {
    kCARemoteAnimationTypeBasic = 1,
};

enum {
    kCARemoteAnimationPropertyAdditive = 1u << 0,
    kCARemoteAnimationPropertyCumulative = 1u << 1,
    kCARemoteAnimationPropertyKnownMask = 0x3u,
};

enum {
    kCARemoteAnimationFlagRemovedOnCompletion = 1u << 0,
    kCARemoteAnimationFlagAutoreverses = 1u << 1,
    kCARemoteAnimationFlagKnownMask = 0x3u,
};

enum {
    kCARemoteTimingFunctionNone = 0,
    kCARemoteTimingFunctionControlPoints = 1,
};

/* Known CGBitmapInfo bits: alpha (0x1F), float components (0x100), byte order
 * (0x7000).  Anything else is not representable by the local CGImage code. */
static const uint32_t kCARemoteBitmapInfoKnownMask = 0x711Fu;

static_assert(sizeof(CATransform3D) == 16 * sizeof(CGFloat),
              "CATransform3D must be sixteen contiguous CGFloats");

#pragma mark - Error reporting

static BOOL CARemoteSceneError(NSString **error, NSString *format, ...) {
    va_list arguments;

    if (error == NULL || *error != nil)
        return NO;

    va_start(arguments, format);
    *error = [[[NSString alloc] initWithFormat: format
                                    arguments: arguments] autorelease];
    va_end(arguments);
    return NO;
}

#pragma mark - Wire writer

typedef struct {
    NSMutableData *data;
    NSString **error;
    NSUInteger layerCount;
} CARemoteSceneWriter;

static BOOL CARemoteSceneWriteBytes(CARemoteSceneWriter *writer,
                                    const void *bytes,
                                    NSUInteger length) {
    NSUInteger current = [writer->data length];

    if (current > kCARemoteSceneMaxBytes ||
        length > kCARemoteSceneMaxBytes - current) {
        return CARemoteSceneError(
                writer->error,
                @"remote scene exceeds the %lu byte transport limit",
                (unsigned long)kCARemoteSceneMaxBytes);
    }

    if (length != 0)
        [writer->data appendBytes: bytes length: length];
    return YES;
}

static BOOL CARemoteSceneWriteU8(CARemoteSceneWriter *writer, uint8_t value) {
    return CARemoteSceneWriteBytes(writer, &value, 1);
}

static BOOL CARemoteSceneWriteU16(CARemoteSceneWriter *writer, uint16_t value) {
    uint8_t bytes[2];

    bytes[0] = (uint8_t)(value & 0xFFu);
    bytes[1] = (uint8_t)((value >> 8) & 0xFFu);
    return CARemoteSceneWriteBytes(writer, bytes, sizeof(bytes));
}

static BOOL CARemoteSceneWriteU32(CARemoteSceneWriter *writer, uint32_t value) {
    uint8_t bytes[4];

    bytes[0] = (uint8_t)(value & 0xFFu);
    bytes[1] = (uint8_t)((value >> 8) & 0xFFu);
    bytes[2] = (uint8_t)((value >> 16) & 0xFFu);
    bytes[3] = (uint8_t)((value >> 24) & 0xFFu);
    return CARemoteSceneWriteBytes(writer, bytes, sizeof(bytes));
}

static BOOL CARemoteSceneWriteU64(CARemoteSceneWriter *writer, uint64_t value) {
    uint8_t bytes[8];
    NSUInteger i;

    for (i = 0; i < sizeof(bytes); i++)
        bytes[i] = (uint8_t)((value >> (8 * i)) & 0xFFu);
    return CARemoteSceneWriteBytes(writer, bytes, sizeof(bytes));
}

static BOOL CARemoteSceneWriteDouble(CARemoteSceneWriter *writer,
                                     double value) {
    uint64_t bits;

    memcpy(&bits, &value, sizeof(bits));
    return CARemoteSceneWriteU64(writer, bits);
}

static BOOL CARemoteSceneWriteString(CARemoteSceneWriter *writer,
                                     NSString *string) {
    NSData *utf8 = [string dataUsingEncoding: NSUTF8StringEncoding
                         allowLossyConversion: NO];
    NSUInteger length;

    if (utf8 == nil) {
        return CARemoteSceneError(writer->error,
                                  @"%@ cannot be represented as UTF-8",
                                  NSStringFromClass([string class]));
    }

    length = [utf8 length];
    if (length > kCARemoteSceneMaxStringBytes) {
        return CARemoteSceneError(
                writer->error, @"%@ exceeds the %d byte string limit",
                NSStringFromClass([string class]),
                kCARemoteSceneMaxStringBytes);
    }

    if (!CARemoteSceneWriteU32(writer, (uint32_t)length))
        return NO;
    return CARemoteSceneWriteBytes(writer, [utf8 bytes], length);
}

static BOOL CARemoteSceneWritePoint(CARemoteSceneWriter *writer,
                                    CGPoint point) {
    return CARemoteSceneWriteDouble(writer, (double)point.x) &&
           CARemoteSceneWriteDouble(writer, (double)point.y);
}

static BOOL CARemoteSceneWriteRect(CARemoteSceneWriter *writer, CGRect rect) {
    return CARemoteSceneWriteDouble(writer, (double)rect.origin.x) &&
           CARemoteSceneWriteDouble(writer, (double)rect.origin.y) &&
           CARemoteSceneWriteDouble(writer, (double)rect.size.width) &&
           CARemoteSceneWriteDouble(writer, (double)rect.size.height);
}

static BOOL CARemoteSceneWriteTransform(CARemoteSceneWriter *writer,
                                        CATransform3D transform) {
    CGFloat values[16];
    NSUInteger i;

    memcpy(values, &transform, sizeof(values));
    for (i = 0; i < 16; i++) {
        if (!CARemoteSceneWriteDouble(writer, (double)values[i]))
            return NO;
    }
    return YES;
}

#pragma mark - Wire reader

typedef struct {
    const uint8_t *bytes;
    NSUInteger length;
    NSUInteger offset;
    NSString **error;
} CARemoteSceneReader;

static BOOL CARemoteSceneReadBytes(CARemoteSceneReader *reader,
                                   void *buffer,
                                   NSUInteger length) {
    if (reader->offset > reader->length ||
        length > reader->length - reader->offset) {
        return CARemoteSceneError(reader->error,
                                  @"remote scene data is truncated");
    }

    if (buffer != NULL && length != 0)
        memcpy(buffer, reader->bytes + reader->offset, length);
    reader->offset += length;
    return YES;
}

static BOOL CARemoteSceneReadU8(CARemoteSceneReader *reader, uint8_t *value) {
    return CARemoteSceneReadBytes(reader, value, 1);
}

static BOOL CARemoteSceneReadU16(CARemoteSceneReader *reader,
                                 uint16_t *value) {
    uint8_t bytes[2];

    if (!CARemoteSceneReadBytes(reader, bytes, sizeof(bytes)))
        return NO;

    *value = (uint16_t)(((uint16_t)bytes[0]) | ((uint16_t)bytes[1] << 8));
    return YES;
}

static BOOL CARemoteSceneReadU32(CARemoteSceneReader *reader,
                                 uint32_t *value) {
    uint8_t bytes[4];

    if (!CARemoteSceneReadBytes(reader, bytes, sizeof(bytes)))
        return NO;

    *value = ((uint32_t)bytes[0]) | ((uint32_t)bytes[1] << 8) |
             ((uint32_t)bytes[2] << 16) | ((uint32_t)bytes[3] << 24);
    return YES;
}

static BOOL CARemoteSceneReadU64(CARemoteSceneReader *reader,
                                 uint64_t *value) {
    uint8_t bytes[8];
    uint64_t result = 0;
    NSUInteger i;

    if (!CARemoteSceneReadBytes(reader, bytes, sizeof(bytes)))
        return NO;

    for (i = 0; i < sizeof(bytes); i++)
        result |= ((uint64_t)bytes[i]) << (8 * i);
    *value = result;
    return YES;
}

static BOOL CARemoteSceneReadDouble(CARemoteSceneReader *reader,
                                    double *value) {
    uint64_t bits;

    if (!CARemoteSceneReadU64(reader, &bits))
        return NO;
    memcpy(value, &bits, sizeof(bits));
    return YES;
}

/* Returns a +1 string, or nil after reporting an error. */
static NSString *CARemoteSceneReadString(CARemoteSceneReader *reader) {
    uint32_t length;
    NSString *result;
    NSUInteger remaining;

    if (!CARemoteSceneReadU32(reader, &length))
        return nil;

    if (length > kCARemoteSceneMaxStringBytes) {
        CARemoteSceneError(reader->error,
                           @"remote scene string exceeds the %d byte limit",
                           kCARemoteSceneMaxStringBytes);
        return nil;
    }

    remaining = reader->length - reader->offset;
    if ((NSUInteger)length > remaining) {
        CARemoteSceneError(reader->error, @"remote scene string is truncated");
        return nil;
    }

    result = [[NSString alloc] initWithBytes: reader->bytes + reader->offset
                                      length: length
                                    encoding: NSUTF8StringEncoding];
    if (result == nil) {
        CARemoteSceneError(reader->error,
                           @"remote scene string is not valid UTF-8");
        return nil;
    }

    reader->offset += length;
    return result;
}

static BOOL CARemoteSceneReadPoint(CARemoteSceneReader *reader,
                                   CGPoint *point) {
    double x, y;

    if (!CARemoteSceneReadDouble(reader, &x) ||
        !CARemoteSceneReadDouble(reader, &y))
        return NO;

    point->x = (CGFloat)x;
    point->y = (CGFloat)y;
    return YES;
}

static BOOL CARemoteSceneReadRect(CARemoteSceneReader *reader, CGRect *rect) {
    double x, y, width, height;

    if (!CARemoteSceneReadDouble(reader, &x) ||
        !CARemoteSceneReadDouble(reader, &y) ||
        !CARemoteSceneReadDouble(reader, &width) ||
        !CARemoteSceneReadDouble(reader, &height))
        return NO;

    rect->origin.x = (CGFloat)x;
    rect->origin.y = (CGFloat)y;
    rect->size.width = (CGFloat)width;
    rect->size.height = (CGFloat)height;
    return YES;
}

static BOOL CARemoteSceneReadTransform(CARemoteSceneReader *reader,
                                       CATransform3D *transform) {
    CGFloat values[16];
    NSUInteger i;

    for (i = 0; i < 16; i++) {
        double value;

        if (!CARemoteSceneReadDouble(reader, &value))
            return NO;
        values[i] = (CGFloat)value;
    }

    memcpy(transform, values, sizeof(values));
    return YES;
}

#pragma mark - Private animation object

/*
 * CAAnimation's -init reads CATransaction (which creates an implicit
 * transaction on the calling thread).  The server decoder must not do that, so
 * decoded animations are instances of this subclass and are configured
 * directly through the protected ivars without ever invoking -init.
 */
typedef struct {
    NSString *keyPath;
    BOOL additive;
    BOOL cumulative;
    id fromValue;
    id toValue;
    id byValue;
    double beginTime;
    double duration;
    double repeatCount;
    double repeatDuration;
    double speed;
    double timeOffset;
    BOOL removedOnCompletion;
    BOOL autoreverses;
    NSString *fillMode;
    BOOL hasTimingFunction;
    double c1x;
    double c1y;
    double c2x;
    double c2y;
} CARemoteAnimationDescription;

@interface _CARemoteSceneBasicAnimation : CABasicAnimation
- (id)_carInitWithDescription: (const CARemoteAnimationDescription *)description;
@end

@implementation _CARemoteSceneBasicAnimation

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wobjc-designated-initializers"
- (id)init {
    /* Intentionally does not call -[CAAnimation init]: that would create an
     * implicit CATransaction on the server thread. */
    return self;
}
#pragma clang diagnostic pop

- (id)_carInitWithDescription: (const CARemoteAnimationDescription *)description {
    _keyPath = [description->keyPath copy];
    _additive = description->additive;
    _cumulative = description->cumulative;
    _fromValue = [description->fromValue retain];
    _toValue = [description->toValue retain];
    _byValue = [description->byValue retain];
    _beginTime = description->beginTime;
    _duration = description->duration;
    _repeatCount = description->repeatCount;
    _repeatDuration = description->repeatDuration;
    _speed = description->speed;
    _timeOffset = description->timeOffset;
    _fillMode = [description->fillMode copy];
    _removedOnCompletion = description->removedOnCompletion;
    _autoreverses = description->autoreverses;

    if (description->hasTimingFunction) {
        _timingFunction = [[CAMediaTimingFunction alloc]
                initWithControlPoints: (CGFloat)description->c1x: (CGFloat)description->c1y
                                      : (CGFloat)description->c2x: (CGFloat)description->c2y];
    }

    return self;
}

- (void)dealloc {
    /* CAAnimation's own dealloc only releases the timing function. */
    [_keyPath release];
    [_fromValue release];
    [_toValue release];
    [_byValue release];
    [_fillMode release];
    [super dealloc];
}

@end

#pragma mark - Private layer construction

typedef struct {
    CGPoint anchorPoint;
    CGPoint position;
    CGRect bounds;
    CGFloat opacity;
    BOOL opaque;
    CATransform3D transform;
    CATransform3D sublayerTransform;
    NSString *minificationFilter;
    NSString *magnificationFilter;
    id contents;
} CARemoteLayerDescription;

/*
 * Decoded layers are configured by writing CALayer's protected ivars directly.
 * Using the public setters would schedule implicit transactions and, for layers
 * attached to a remote context, mark contexts dirty from the server thread.
 */
@interface CALayer (CARemoteSceneConstruction)
- (void)_carRemoteSceneApplyDescription: (const CARemoteLayerDescription *)description;
- (void)_carRemoteSceneAttachSublayers: (NSArray *)sublayers;
- (void)_carRemoteSceneAddAnimation: (CAAnimation *)animation forKey: (NSString *)key;
@end

@implementation CALayer (CARemoteSceneConstruction)

- (void)_carRemoteSceneApplyDescription: (const CARemoteLayerDescription *)description {
    _anchorPoint = description->anchorPoint;
    _position = description->position;
    _bounds = description->bounds;
    _opacity = description->opacity;
    _opaque = description->opaque;
    _transform = description->transform;
    _sublayerTransform = description->sublayerTransform;

    /* -init installed the default filter constants; replace them with exactly
     * what the producer had, including nil. */
    NSString *minification = [description->minificationFilter copy];
    NSString *magnification = [description->magnificationFilter copy];
    [_minificationFilter release];
    [_magnificationFilter release];
    _minificationFilter = minification;
    _magnificationFilter = magnification;

    id contents = [description->contents retain];
    [_contents release];
    _contents = contents;
}

- (void)_carRemoteSceneAttachSublayers: (NSArray *)sublayers {
    [sublayers retain];
    [_sublayers release];
    _sublayers = sublayers;

    for (CALayer *child in sublayers)
        child->_superlayer = self;
}

- (void)_carRemoteSceneAddAnimation: (CAAnimation *)animation forKey: (NSString *)key {
    [_animations setObject: animation forKey: key];
}

@end

#pragma mark - Private pixel data provider

/*
 * CGDataProviderCreateWithData in this tree ignores its info/release callback,
 * so caller-owned storage cannot be tied to the provider that way.  The
 * provider itself is an Objective-C object, so the received scene storage is
 * attached to it with an associated object: while the provider (and therefore
 * the decoded CGImage that retains it) is alive, the storage stays mapped, and
 * the pixel bytes are used in place without copying.
 */
static char kCARemoteSceneStorageKey;

/* This tree's CGDataProviderCreateWithData ignores the callback; keep it
 * non-NULL so an implementation that honours it still cannot call a null
 * function pointer.  Storage is owned by the associated object, not here. */
static void CARemoteScenePixelRelease(void *info,
                                      const void *bytes,
                                      size_t length) {
    (void)info;
    (void)bytes;
    (void)length;
}

static CGDataProviderRef CARemoteSceneCreatePixelProvider(NSData *sceneData,
                                                          NSUInteger offset,
                                                          NSUInteger length) {
    CGDataProviderRef provider;

    if (sceneData == nil || length == 0 || offset > [sceneData length] ||
        length > [sceneData length] - offset) {
        return NULL;
    }

    provider = CGDataProviderCreateWithData(
            NULL, (const uint8_t *)[sceneData bytes] + offset, (size_t)length,
            CARemoteScenePixelRelease);
    if (provider == NULL)
        return NULL;

    objc_setAssociatedObject((id)provider, &kCARemoteSceneStorageKey, sceneData,
                             OBJC_ASSOCIATION_RETAIN);
    return provider;
}

#pragma mark - Animation value encoding

static BOOL CARemoteSceneWriteValue(CARemoteSceneWriter *writer, id value) {
    if (value == nil)
        return CARemoteSceneWriteU8(writer, kCARemoteValueNone);

    if ([value isKindOfClass: [NSNumber class]]) {
        return CARemoteSceneWriteU8(writer, kCARemoteValueScalar) &&
               CARemoteSceneWriteDouble(writer, [(NSNumber *)value doubleValue]);
    }

    if ([value isKindOfClass: [NSValue class]]) {
        const char *type = [(NSValue *)value objCType];

        if (type != NULL && strcmp(type, @encode(CGPoint)) == 0) {
            CGPoint point = [(NSValue *)value pointValue];

            return CARemoteSceneWriteU8(writer, kCARemoteValuePoint) &&
                   CARemoteSceneWritePoint(writer, point);
        }

        if (type != NULL && strcmp(type, @encode(CGRect)) == 0) {
            CGRect rect = [(NSValue *)value rectValue];

            return CARemoteSceneWriteU8(writer, kCARemoteValueRect) &&
                   CARemoteSceneWriteRect(writer, rect);
        }

        return CARemoteSceneError(
                writer->error,
                @"animation value of NSValue type %s is not a scalar, CGPoint "
                @"or CGRect",
                type != NULL ? type : "?");
    }

    return CARemoteSceneError(
            writer->error,
            @"animation value of class %@ is not an NSNumber/NSValue",
            NSStringFromClass([value class]));
}

/* On success *valueOut receives a +1 object, or nil for an encoded "none". */
static BOOL CARemoteSceneReadValue(CARemoteSceneReader *reader, id *valueOut) {
    uint8_t kind;

    if (!CARemoteSceneReadU8(reader, &kind))
        return NO;

    switch (kind) {
    case kCARemoteValueNone:
        *valueOut = nil;
        return YES;

    case kCARemoteValueScalar: {
        double value;

        if (!CARemoteSceneReadDouble(reader, &value))
            return NO;
        *valueOut = [[NSNumber alloc] initWithDouble: value];
        return YES;
    }

    case kCARemoteValuePoint: {
        CGPoint point;

        if (!CARemoteSceneReadPoint(reader, &point))
            return NO;
        *valueOut = [[NSValue alloc] initWithBytes: &point objCType: @encode(CGPoint)];
        return YES;
    }

    case kCARemoteValueRect: {
        CGRect rect;

        if (!CARemoteSceneReadRect(reader, &rect))
            return NO;
        *valueOut = [[NSValue alloc] initWithBytes: &rect objCType: @encode(CGRect)];
        return YES;
    }

    default:
        return CARemoteSceneError(
                reader->error,
                @"remote scene animation value has unknown kind %u",
                (unsigned)kind);
    }
}

#pragma mark - Image encoding

/*
 * Onyx2D exposes no colour-space name or ICC accessor, so the colour model and
 * component count are the meaningful, reconstructible colour-space state.
 */
static BOOL CARemoteSceneImageColorModel(CGColorSpaceRef colorSpace,
                                         BOOL isMask,
                                         int32_t *modelOut,
                                         uint32_t *componentsOut,
                                         NSString **error) {
    CGColorSpaceModel model;
    size_t components;
    int32_t expectedModel;
    uint32_t expectedComponents;

    if (colorSpace == NULL)
        return CARemoteSceneError(error, @"image has no colour space");

    model = CGColorSpaceGetModel(colorSpace);
    components = CGColorSpaceGetNumberOfComponents(colorSpace);

    switch (model) {
    case kCGColorSpaceModelMonochrome:
        expectedModel = kCGColorSpaceModelMonochrome;
        expectedComponents = 1;
        break;
    case kCGColorSpaceModelRGB:
        expectedModel = kCGColorSpaceModelRGB;
        expectedComponents = 3;
        break;
    case kCGColorSpaceModelCMYK:
        expectedModel = kCGColorSpaceModelCMYK;
        expectedComponents = 4;
        break;
    default:
        return CARemoteSceneError(
                error,
                @"image colour-space model %d is not renderable by the local "
                @"CGImage implementation",
                (int)model);
    }

    if (isMask && expectedModel != kCGColorSpaceModelMonochrome) {
        return CARemoteSceneError(
                error, @"image mask has a non-monochrome colour space");
    }

    if (components != expectedComponents) {
        return CARemoteSceneError(
                error,
                @"image colour space reports %zu components, expected %u",
                components, (unsigned)expectedComponents);
    }

    *modelOut = expectedModel;
    *componentsOut = expectedComponents;
    return YES;
}

static BOOL CARemoteSceneWriteRawImage(CARemoteSceneWriter *writer,
                                       CGImageRef image) {
    CGDataProviderRef provider;
    NSData *pixels = nil;
    BOOL ownedPixels = NO;
    CGColorSpaceRef colorSpace;
    BOOL isMask;
    BOOL interpolate;
    size_t width, height, bitsPerComponent, bitsPerPixel, bytesPerRow;
    uint64_t minimumRowBytes;
    uint64_t totalBytes;
    uint32_t imageFlags = 0;
    uint32_t bitmapInfo;
    CGColorRenderingIntent renderingIntent;
    int32_t colorModel = 0;
    uint32_t colorComponents = 0;
    BOOL success;

    width = CGImageGetWidth(image);
    height = CGImageGetHeight(image);
    bitsPerComponent = CGImageGetBitsPerComponent(image);
    bitsPerPixel = CGImageGetBitsPerPixel(image);
    bytesPerRow = CGImageGetBytesPerRow(image);
    bitmapInfo = (uint32_t)CGImageGetBitmapInfo(image);
    renderingIntent = CGImageGetRenderingIntent(image);
    isMask = CGImageIsMask(image) ? YES : NO;
    interpolate = CGImageGetShouldInterpolate(image) ? YES : NO;

    if (width == 0 || height == 0 || width > kCARemoteSceneMaxImageDimension ||
        height > kCARemoteSceneMaxImageDimension) {
        return CARemoteSceneError(
                writer->error,
                @"image dimensions %zux%zu are outside the supported 1..%d range",
                width, height, kCARemoteSceneMaxImageDimension);
    }

    if (bitsPerComponent == 0 || bitsPerComponent > 32 ||
        bitsPerPixel == 0 || bitsPerPixel > 128) {
        return CARemoteSceneError(
                writer->error,
                @"image formats with %zu bits/component and %zu bits/pixel are "
                @"not supported",
                bitsPerComponent, bitsPerPixel);
    }

    if (bytesPerRow == 0 || bytesPerRow > kCARemoteSceneMaxBytesPerRow) {
        return CARemoteSceneError(
                writer->error,
                @"image row stride %zu is outside the supported 1..%d range",
                bytesPerRow, kCARemoteSceneMaxBytesPerRow);
    }

    minimumRowBytes = ((uint64_t)width * (uint64_t)bitsPerPixel + 7) / 8;
    if ((uint64_t)bytesPerRow < minimumRowBytes) {
        return CARemoteSceneError(
                writer->error,
                @"image row stride %zu is smaller than the %llu bytes required "
                @"for %zu pixels at %zu bits/pixel",
                bytesPerRow, (unsigned long long)minimumRowBytes, width,
                bitsPerPixel);
    }

    totalBytes = (uint64_t)bytesPerRow * (uint64_t)height;
    if (totalBytes > kCARemoteSceneMaxBytes) {
        return CARemoteSceneError(writer->error,
                                  @"image pixel data exceeds the scene limit");
    }

    if ((bitmapInfo & ~kCARemoteBitmapInfoKnownMask) != 0 ||
        (bitmapInfo & kCGBitmapAlphaInfoMask) > kCGImageAlphaOnly ||
        (bitmapInfo & kCGBitmapByteOrderMask) == 0x5000 ||
        (bitmapInfo & kCGBitmapByteOrderMask) == 0x6000 ||
        (bitmapInfo & kCGBitmapByteOrderMask) == 0x7000) {
        return CARemoteSceneError(
                writer->error,
                @"image bitmap info 0x%08x is not supported by the local "
                @"CGImage implementation",
                bitmapInfo);
    }

    if (renderingIntent < kCGRenderingIntentDefault ||
        renderingIntent > kCGRenderingIntentPerceptual) {
        return CARemoteSceneError(
                writer->error,
                @"image rendering intent %d is outside the known range",
                (int)renderingIntent);
    }

    colorSpace = CGImageGetColorSpace(image);
    if (!CARemoteSceneImageColorModel(colorSpace, isMask, &colorModel,
                                      &colorComponents, writer->error)) {
        return NO;
    }

    provider = CGImageGetDataProvider(image);
    if (provider == NULL) {
        return CARemoteSceneError(writer->error,
                                  @"image has no pixel data provider");
    }

    /* Prefer the provider's own storage to avoid an extra pixel copy. */
    if ([(id<CARemoteSceneProviderData>)(id)provider isDirectAccess]) {
        pixels = [(id<CARemoteSceneProviderData>)(id)provider data];
        if (pixels != nil && (uint64_t)[pixels length] < totalBytes)
            pixels = nil;
    }

    if (pixels == nil) {
        pixels = (NSData *)CGDataProviderCopyData(provider);
        ownedPixels = YES;
    }

    if (pixels == nil || (uint64_t)[pixels length] < totalBytes) {
        uint64_t available = pixels != nil ? (uint64_t)[pixels length] : 0;

        if (ownedPixels) {
            [pixels release];
            pixels = nil;
        }
        return CARemoteSceneError(
                writer->error,
                @"image has %llu readable pixel bytes but %llu are required; "
                @"it is not backed by directly readable pixels",
                (unsigned long long)available,
                (unsigned long long)totalBytes);
    }

    if (isMask)
        imageFlags |= kCARemoteImageFlagMask;
    if (interpolate)
        imageFlags |= kCARemoteImageFlagInterpolate;

    success =
        CARemoteSceneWriteU32(writer, imageFlags) &&
        CARemoteSceneWriteU32(writer, (uint32_t)width) &&
        CARemoteSceneWriteU32(writer, (uint32_t)height) &&
        CARemoteSceneWriteU32(writer, (uint32_t)bitsPerComponent) &&
        CARemoteSceneWriteU32(writer, (uint32_t)bitsPerPixel) &&
        CARemoteSceneWriteU32(writer, (uint32_t)bytesPerRow) &&
        CARemoteSceneWriteU32(writer, bitmapInfo) &&
        CARemoteSceneWriteU32(writer, (uint32_t)renderingIntent) &&
        CARemoteSceneWriteU32(writer, (uint32_t)colorModel) &&
        CARemoteSceneWriteU32(writer, colorComponents) &&
        CARemoteSceneWriteU64(writer, totalBytes) &&
        CARemoteSceneWriteBytes(writer, [pixels bytes], (NSUInteger)totalBytes);

    if (ownedPixels)
        [pixels release];

    return success;
}

/*
 * Rasterise a CGImage whose storage is not raw pixel data (decoder-backed or a
 * custom decode array) through the real CoreGraphics bitmap path.  The result
 * is tightly packed, premultiplied RGBA8 in device RGB, i.e. something the raw
 * writer can carry verbatim.  Failure is reported, never faked.
 */
static CGImageRef CARemoteSceneNormalizeImage(CGImageRef image,
                                              NSString **error) {
    size_t width = CGImageGetWidth(image);
    size_t height = CGImageGetHeight(image);
    size_t bytesPerRow;
    size_t bytesLength;
    void *bytes;
    CGColorSpaceRef colorSpace;
    CGContextRef context;
    CGImageRef normalized;

    if (width == 0 || height == 0 ||
        width > kCARemoteSceneMaxImageDimension ||
        height > kCARemoteSceneMaxImageDimension) {
        CARemoteSceneError(
                error,
                @"image dimensions %zux%zu are outside the supported 1..%d "
                @"range for rasterisation",
                width, height, kCARemoteSceneMaxImageDimension);
        return NULL;
    }

    if (height > kCARemoteSceneMaxBytes / 4 / width) {
        CARemoteSceneError(error,
                           @"rasterised image exceeds the scene size limit");
        return NULL;
    }

    bytesPerRow = width * 4;
    if (bytesPerRow > kCARemoteSceneMaxBytesPerRow) {
        CARemoteSceneError(error, @"rasterised image row stride is too large");
        return NULL;
    }
    bytesLength = bytesPerRow * height;

    bytes = calloc(bytesLength, 1);
    if (bytes == NULL) {
        CARemoteSceneError(error,
                           @"unable to allocate the rasterisation buffer");
        return NULL;
    }

    colorSpace = CGColorSpaceCreateDeviceRGB();
    if (colorSpace == NULL) {
        free(bytes);
        CARemoteSceneError(
                error, @"unable to create the rasterisation colour space");
        return NULL;
    }

    context = CGBitmapContextCreate(bytes, width, height, 8, bytesPerRow,
                                    colorSpace,
                                    kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(colorSpace);
    if (context == NULL) {
        free(bytes);
        CARemoteSceneError(
                error, @"unable to create the rasterisation bitmap context");
        return NULL;
    }

    CGContextDrawImage(context, CGRectMake(0, 0, (CGFloat)width,
                                           (CGFloat)height),
                       image);
    // Transfer the raster buffer to the image instead of copying it through
    // CGBitmapContextCreateImage; the wire writer performs the required copy.
    NSData *storage = [[NSData alloc] initWithBytesNoCopy: bytes
                                                  length: bytesLength
                                            freeWhenDone: YES];
    CGDataProviderRef provider = storage == nil ? NULL :
            CGDataProviderCreateWithCFData((CFDataRef)storage);
    normalized = provider == NULL ? NULL :
            CGImageCreate(width, height, 8, 32, bytesPerRow,
                          CGBitmapContextGetColorSpace(context),
                          kCGImageAlphaPremultipliedLast, provider, NULL,
                          CGImageGetShouldInterpolate(image),
                          CGImageGetRenderingIntent(image));
    CGContextRelease(context);
    if (provider != NULL)
        CGDataProviderRelease(provider);
    [storage release];
    if (storage == nil)
        free(bytes);

    if (normalized == NULL) {
        CARemoteSceneError(error,
                           @"unable to create the rasterised image");
        return NULL;
    }

    return normalized;
}

static BOOL CARemoteSceneWriteImage(CARemoteSceneWriter *writer,
                                    CGImageRef image) {
    CGImageRef normalized;
    BOOL result;

    if (image == NULL)
        return CARemoteSceneError(writer->error, @"image contents are nil");

    if (O2ImageGetImageDecoder(image) == NULL && CGImageGetDecode(image) == NULL)
        return CARemoteSceneWriteRawImage(writer, image);

    if (CGImageIsMask(image)) {
        return CARemoteSceneError(
                writer->error,
                @"a mask image with non-raw storage cannot be rasterised");
    }

    {
        size_t width = CGImageGetWidth(image);
        size_t height = CGImageGetHeight(image);
        NSUInteger used = [writer->data length];

        if (width != 0 && height != 0 &&
            height > (kCARemoteSceneMaxBytes - used) / 4 / width) {
            return CARemoteSceneError(
                    writer->error,
                    @"rasterised image would exceed the remaining scene size");
        }
    }

    normalized = CARemoteSceneNormalizeImage(image, writer->error);
    if (normalized == NULL)
        return NO;

    result = CARemoteSceneWriteRawImage(writer, normalized);
    CGImageRelease(normalized);
    return result;
}

/* Returns a +1 image, or NULL after reporting an error. */
static CGImageRef CARemoteSceneReadImage(CARemoteSceneReader *reader,
                                         NSData *sceneData) {
    uint32_t flags = 0;
    uint32_t width = 0, height = 0;
    uint32_t bitsPerComponent = 0, bitsPerPixel = 0, bytesPerRow = 0;
    uint32_t bitmapInfo = 0;
    uint32_t renderingIntent = 0;
    uint32_t colorModel = 0, colorComponents = 0;
    uint64_t dataLength = 0;
    uint64_t minimumRowBytes;
    BOOL isMask, interpolate;
    NSUInteger pixelOffset;
    CGColorSpaceRef colorSpace = NULL;
    CGDataProviderRef provider = NULL;
    CGImageRef image = NULL;

    if (!CARemoteSceneReadU32(reader, &flags) ||
        !CARemoteSceneReadU32(reader, &width) ||
        !CARemoteSceneReadU32(reader, &height) ||
        !CARemoteSceneReadU32(reader, &bitsPerComponent) ||
        !CARemoteSceneReadU32(reader, &bitsPerPixel) ||
        !CARemoteSceneReadU32(reader, &bytesPerRow) ||
        !CARemoteSceneReadU32(reader, &bitmapInfo) ||
        !CARemoteSceneReadU32(reader, &renderingIntent) ||
        !CARemoteSceneReadU32(reader, &colorModel) ||
        !CARemoteSceneReadU32(reader, &colorComponents) ||
        !CARemoteSceneReadU64(reader, &dataLength)) {
        return NULL;
    }

    if ((flags & ~kCARemoteImageFlagKnownMask) != 0) {
        CARemoteSceneError(reader->error,
                           @"remote scene image has unknown flags 0x%08x",
                           flags);
        return NULL;
    }
    isMask = (flags & kCARemoteImageFlagMask) != 0;
    interpolate = (flags & kCARemoteImageFlagInterpolate) != 0;

    if (width == 0 || height == 0 || width > kCARemoteSceneMaxImageDimension ||
        height > kCARemoteSceneMaxImageDimension) {
        CARemoteSceneError(
                reader->error,
                @"remote scene image dimensions %ux%u are outside the "
                @"supported 1..%d range",
                width, height, kCARemoteSceneMaxImageDimension);
        return NULL;
    }

    if (bitsPerComponent == 0 || bitsPerComponent > 32 ||
        bitsPerPixel == 0 || bitsPerPixel > 128) {
        CARemoteSceneError(reader->error,
                           @"remote scene image has an unsupported pixel format "
                           @"(%u bits/component, %u bits/pixel)",
                           bitsPerComponent, bitsPerPixel);
        return NULL;
    }

    if (bytesPerRow == 0 || bytesPerRow > kCARemoteSceneMaxBytesPerRow) {
        CARemoteSceneError(reader->error,
                           @"remote scene image row stride %u is outside the "
                           @"supported range",
                           bytesPerRow);
        return NULL;
    }

    minimumRowBytes = ((uint64_t)width * (uint64_t)bitsPerPixel + 7) / 8;
    if ((uint64_t)bytesPerRow < minimumRowBytes ||
        dataLength != (uint64_t)bytesPerRow * (uint64_t)height ||
        dataLength > kCARemoteSceneMaxBytes) {
        CARemoteSceneError(reader->error,
                           @"remote scene image has inconsistent pixel size");
        return NULL;
    }

    if ((bitmapInfo & ~kCARemoteBitmapInfoKnownMask) != 0 ||
        (bitmapInfo & kCGBitmapAlphaInfoMask) > kCGImageAlphaOnly ||
        (bitmapInfo & kCGBitmapByteOrderMask) == 0x5000 ||
        (bitmapInfo & kCGBitmapByteOrderMask) == 0x6000 ||
        (bitmapInfo & kCGBitmapByteOrderMask) == 0x7000) {
        CARemoteSceneError(reader->error,
                           @"remote scene image bitmap info 0x%08x is not "
                           @"supported",
                           bitmapInfo);
        return NULL;
    }

    if (renderingIntent > kCGRenderingIntentPerceptual) {
        CARemoteSceneError(reader->error,
                           @"remote scene image rendering intent %u is not "
                           @"supported",
                           renderingIntent);
        return NULL;
    }

    switch (colorModel) {
    case kCGColorSpaceModelMonochrome:
        if (colorComponents != 1) {
            CARemoteSceneError(
                    reader->error,
                    @"remote scene image colour space component count does not "
                    @"match its model");
            return NULL;
        }
        if (!isMask)
            colorSpace = CGColorSpaceCreateDeviceGray();
        break;

    case kCGColorSpaceModelRGB:
        if (isMask || colorComponents != 3) {
            CARemoteSceneError(
                    reader->error,
                    @"remote scene image colour space component count does not "
                    @"match its model");
            return NULL;
        }
        colorSpace = CGColorSpaceCreateDeviceRGB();
        break;

    case kCGColorSpaceModelCMYK:
        if (isMask || colorComponents != 4) {
            CARemoteSceneError(
                    reader->error,
                    @"remote scene image colour space component count does not "
                    @"match its model");
            return NULL;
        }
        colorSpace = CGColorSpaceCreateDeviceCMYK();
        break;

    default:
        CARemoteSceneError(
                reader->error,
                @"remote scene image colour-space model %u is not supported by "
                @"the local CGImage implementation",
                colorModel);
        return NULL;
    }

    if (dataLength > (uint64_t)(reader->length - reader->offset)) {
        CARemoteSceneError(reader->error,
                           @"remote scene image pixel data is truncated");
        if (colorSpace != NULL)
            CGColorSpaceRelease(colorSpace);
        return NULL;
    }

    pixelOffset = reader->offset;
    reader->offset += (NSUInteger)dataLength;

    provider = CARemoteSceneCreatePixelProvider(sceneData, pixelOffset,
                                                (NSUInteger)dataLength);
    if (provider == NULL) {
        CARemoteSceneError(reader->error,
                           @"unable to create a pixel provider over the scene");
        if (colorSpace != NULL)
            CGColorSpaceRelease(colorSpace);
        return NULL;
    }

    if (isMask) {
        image = CGImageMaskCreate(width, height, bitsPerComponent, bitsPerPixel,
                                  bytesPerRow, provider, NULL,
                                  interpolate ? true : false);
    } else {
        image = CGImageCreate(width, height, bitsPerComponent, bitsPerPixel,
                              bytesPerRow, colorSpace,
                              (CGBitmapInfo)bitmapInfo, provider, NULL,
                              interpolate ? true : false,
                              (CGColorRenderingIntent)renderingIntent);
    }

    CGDataProviderRelease(provider);
    if (colorSpace != NULL)
        CGColorSpaceRelease(colorSpace);

    if (image == NULL) {
        CARemoteSceneError(
                reader->error,
                @"the local CGImage implementation rejected the encoded image "
                @"format");
        return NULL;
    }

    return image;
}

#pragma mark - Animation encoding

static BOOL CARemoteSceneWriteAnimation(CARemoteSceneWriter *writer,
                                        NSString *key,
                                        CAAnimation *animation) {
    CABasicAnimation *basic;
    NSString *keyPath;
    NSString *fillMode;
    CAMediaTimingFunction *timingFunction;
    uint8_t propertyFlags = 0;
    uint8_t animationFlags = 0;
    id fromValue, toValue, byValue;

    if (![animation isKindOfClass: [CABasicAnimation class]]) {
        return CARemoteSceneError(
                writer->error,
                @"animation %@ of class %@ is not a CABasicAnimation",
                key, NSStringFromClass([animation class]));
    }

    basic = (CABasicAnimation *)animation;
    keyPath = [basic keyPath];
    fillMode = [basic fillMode];
    timingFunction = [basic timingFunction];
    fromValue = [basic fromValue];
    toValue = [basic toValue];
    byValue = [basic byValue];

    if (keyPath != nil && ![keyPath isKindOfClass: [NSString class]]) {
        return CARemoteSceneError(writer->error,
                                  @"animation key path is not a string");
    }
    if (fillMode != nil && ![fillMode isKindOfClass: [NSString class]]) {
        return CARemoteSceneError(writer->error,
                                  @"animation fill mode is not a string");
    }

    if ([basic isAdditive])
        propertyFlags |= kCARemoteAnimationPropertyAdditive;
    if ([basic isCumulative])
        propertyFlags |= kCARemoteAnimationPropertyCumulative;

    if ([basic isRemovedOnCompletion])
        animationFlags |= kCARemoteAnimationFlagRemovedOnCompletion;
    if ([basic autoreverses])
        animationFlags |= kCARemoteAnimationFlagAutoreverses;

    if (!CARemoteSceneWriteString(writer, key) ||
        !CARemoteSceneWriteU8(writer, kCARemoteAnimationTypeBasic) ||
        !CARemoteSceneWriteU8(writer, keyPath != nil ? 1 : 0)) {
        return NO;
    }

    if (keyPath != nil && !CARemoteSceneWriteString(writer, keyPath))
        return NO;

    if (!CARemoteSceneWriteU8(writer, propertyFlags) ||
        !CARemoteSceneWriteValue(writer, fromValue) ||
        !CARemoteSceneWriteValue(writer, toValue) ||
        !CARemoteSceneWriteValue(writer, byValue) ||
        !CARemoteSceneWriteDouble(writer, (double)[basic beginTime]) ||
        !CARemoteSceneWriteDouble(writer, (double)[basic duration]) ||
        !CARemoteSceneWriteDouble(writer, (double)[basic repeatCount]) ||
        !CARemoteSceneWriteDouble(writer, (double)[basic repeatDuration]) ||
        !CARemoteSceneWriteDouble(writer, (double)[basic speed]) ||
        !CARemoteSceneWriteDouble(writer, (double)[basic timeOffset]) ||
        !CARemoteSceneWriteU8(writer, animationFlags) ||
        !CARemoteSceneWriteU8(writer, fillMode != nil ? 1 : 0)) {
        return NO;
    }

    if (fillMode != nil && !CARemoteSceneWriteString(writer, fillMode))
        return NO;

    if (timingFunction == nil)
        return CARemoteSceneWriteU8(writer, kCARemoteTimingFunctionNone);

    CGFloat point1[2];
    CGFloat point2[2];
    [timingFunction getControlPointAtIndex: 1 values: point1];
    [timingFunction getControlPointAtIndex: 2 values: point2];

    return CARemoteSceneWriteU8(writer, kCARemoteTimingFunctionControlPoints) &&
           CARemoteSceneWriteDouble(writer, (double)point1[0]) &&
           CARemoteSceneWriteDouble(writer, (double)point1[1]) &&
           CARemoteSceneWriteDouble(writer, (double)point2[0]) &&
           CARemoteSceneWriteDouble(writer, (double)point2[1]);
}

/* Returns a +1 animation and a +1 key, or nil after reporting an error. */
static CAAnimation *CARemoteSceneReadAnimation(CARemoteSceneReader *reader,
                                               NSString **keyOut) {
    NSString *key = nil;
    CARemoteAnimationDescription description;
    CAAnimation *animation = nil;
    uint8_t type = 0;
    uint8_t keyPathPresent = 0;
    uint8_t propertyFlags = 0;
    uint8_t animationFlags = 0;
    uint8_t fillModePresent = 0;
    uint8_t timingFunctionKind = 0;
    BOOL ok = NO;

    memset(&description, 0, sizeof(description));

    key = CARemoteSceneReadString(reader);
    if (key == nil)
        return nil;

    if (!CARemoteSceneReadU8(reader, &type) ||
        type != kCARemoteAnimationTypeBasic) {
        CARemoteSceneError(reader->error,
                           @"remote scene animation has an unsupported type");
        goto done;
    }

    if (!CARemoteSceneReadU8(reader, &keyPathPresent) || keyPathPresent > 1) {
        CARemoteSceneError(reader->error,
                           @"remote scene animation key path flag is invalid");
        goto done;
    }
    if (keyPathPresent) {
        description.keyPath = CARemoteSceneReadString(reader);
        if (description.keyPath == nil)
            goto done;
    }

    if (!CARemoteSceneReadU8(reader, &propertyFlags) ||
        (propertyFlags & ~kCARemoteAnimationPropertyKnownMask) != 0) {
        CARemoteSceneError(reader->error,
                           @"remote scene animation properties are invalid");
        goto done;
    }
    description.additive =
            (propertyFlags & kCARemoteAnimationPropertyAdditive) != 0;
    description.cumulative =
            (propertyFlags & kCARemoteAnimationPropertyCumulative) != 0;

    if (!CARemoteSceneReadValue(reader, &description.fromValue) ||
        !CARemoteSceneReadValue(reader, &description.toValue) ||
        !CARemoteSceneReadValue(reader, &description.byValue)) {
        goto done;
    }

    if (!CARemoteSceneReadDouble(reader, &description.beginTime) ||
        !CARemoteSceneReadDouble(reader, &description.duration) ||
        !CARemoteSceneReadDouble(reader, &description.repeatCount) ||
        !CARemoteSceneReadDouble(reader, &description.repeatDuration) ||
        !CARemoteSceneReadDouble(reader, &description.speed) ||
        !CARemoteSceneReadDouble(reader, &description.timeOffset)) {
        goto done;
    }

    if (!CARemoteSceneReadU8(reader, &animationFlags) ||
        (animationFlags & ~kCARemoteAnimationFlagKnownMask) != 0) {
        CARemoteSceneError(reader->error,
                           @"remote scene animation flags are invalid");
        goto done;
    }
    description.removedOnCompletion =
            (animationFlags & kCARemoteAnimationFlagRemovedOnCompletion) != 0;
    description.autoreverses =
            (animationFlags & kCARemoteAnimationFlagAutoreverses) != 0;

    if (!CARemoteSceneReadU8(reader, &fillModePresent) || fillModePresent > 1) {
        CARemoteSceneError(reader->error,
                           @"remote scene animation fill-mode flag is invalid");
        goto done;
    }
    if (fillModePresent) {
        description.fillMode = CARemoteSceneReadString(reader);
        if (description.fillMode == nil)
            goto done;
    }

    if (!CARemoteSceneReadU8(reader, &timingFunctionKind) ||
        timingFunctionKind > kCARemoteTimingFunctionControlPoints) {
        CARemoteSceneError(
                reader->error,
                @"remote scene animation timing-function kind is invalid");
        goto done;
    }
    if (timingFunctionKind == kCARemoteTimingFunctionControlPoints) {
        description.hasTimingFunction = YES;
        if (!CARemoteSceneReadDouble(reader, &description.c1x) ||
            !CARemoteSceneReadDouble(reader, &description.c1y) ||
            !CARemoteSceneReadDouble(reader, &description.c2x) ||
            !CARemoteSceneReadDouble(reader, &description.c2y)) {
            goto done;
        }
    }

    animation = [[_CARemoteSceneBasicAnimation alloc]
            _carInitWithDescription: &description];
    if (animation == nil) {
        CARemoteSceneError(reader->error,
                           @"unable to create the decoded animation");
        goto done;
    }

    ok = YES;

done:
    [description.keyPath release];
    [description.fromValue release];
    [description.toValue release];
    [description.byValue release];
    [description.fillMode release];

    if (!ok) {
        [animation release];
        [key release];
        return nil;
    }

    *keyOut = key;
    return animation;
}

#pragma mark - Layer encoding

static BOOL CARemoteSceneWriteLayer(CARemoteSceneWriter *writer,
                                    CALayer *layer,
                                    NSUInteger depth);

static NSInteger CARemoteSceneCompareKeys(id left, id right, void *context) {
    const char *leftBytes;
    const char *rightBytes;

    (void)context;

    leftBytes = [(NSString *)left UTF8String];
    rightBytes = [(NSString *)right UTF8String];
    if (leftBytes == NULL)
        leftBytes = "";
    if (rightBytes == NULL)
        rightBytes = "";

    return (NSInteger)strcmp(leftBytes, rightBytes);
}

static BOOL CARemoteSceneWriteAnimations(CARemoteSceneWriter *writer,
                                         CALayer *layer) {
    NSArray *keys = [layer animationKeys];
    NSUInteger count;
    NSUInteger i;

    if (keys == nil)
        keys = [NSArray array];

    count = [keys count];
    if (count > kCARemoteSceneMaxAnimationsPerLayer) {
        return CARemoteSceneError(
                writer->error,
                @"layer has %lu animations; the transport limit is %d",
                (unsigned long)count, kCARemoteSceneMaxAnimationsPerLayer);
    }

    keys = [keys sortedArrayUsingFunction: CARemoteSceneCompareKeys
                                  context: NULL];

    if (!CARemoteSceneWriteU32(writer, (uint32_t)count))
        return NO;

    for (i = 0; i < count; i++) {
        NSString *key = [keys objectAtIndex: i];
        CAAnimation *animation;

        if (![key isKindOfClass: [NSString class]]) {
            return CARemoteSceneError(writer->error,
                                      @"layer animation key is not a string");
        }

        animation = [layer animationForKey: key];
        if (animation == nil) {
            return CARemoteSceneError(
                    writer->error,
                    @"layer reports animation key %@ but has no animation",
                    key);
        }

        if (!CARemoteSceneWriteAnimation(writer, key, animation))
            return NO;
    }

    return YES;
}

/*
 * Reject layer classes whose drawing semantics cannot be represented by base
 * CALayer fields.  A nested CALayerHost is rejected because its context id is
 * local to the source render server; reinterpreting that id against another
 * server would resolve an unrelated (or the same) scene.  Any other
 * -_copyHostedLayer override would hide pixels this codec cannot see.
 */
static BOOL CARemoteSceneCheckLayerRepresentable(CARemoteSceneWriter *writer,
                                                 CALayer *layer) {
    Class metalClass = NSClassFromString(@"CAMetalLayer");
    IMP implementation;
    IMP baseImplementation;

    if (metalClass != Nil && [layer isKindOfClass: metalClass]) {
        return CARemoteSceneError(
                writer->error,
                @"CAMetalLayer contents live in a local GL texture and cannot "
                @"be carried by a scene snapshot");
    }

    if ([layer isKindOfClass: [CALayerHost class]]) {
        return CARemoteSceneError(
                writer->error,
                @"CALayerHost is not supported inside a published scene: its "
                @"context id belongs to the source render server and cannot be "
                @"carried to another one");
    }

    implementation = [layer methodForSelector: @selector(_copyHostedLayer)];
    baseImplementation =
            [CALayer instanceMethodForSelector: @selector(_copyHostedLayer)];
    if (implementation != baseImplementation) {
        return CARemoteSceneError(
                writer->error,
                @"layer class %@ overrides -_copyHostedLayer; its hosted "
                @"content cannot be represented",
                NSStringFromClass([layer class]));
    }

    return YES;
}

static BOOL CARemoteSceneWriteLayer(CARemoteSceneWriter *writer,
                                    CALayer *layer,
                                    NSUInteger depth) {
    NSArray *sublayers;
    NSUInteger sublayerCount;
    NSUInteger i;
    uint32_t flags = 0;
    uint8_t contentsKind = kCARemoteContentsNone;
    id contents;
    NSString *minificationFilter;
    NSString *magnificationFilter;

    if (depth > kCARemoteSceneMaxDepth) {
        return CARemoteSceneError(
                writer->error, @"layer tree exceeds the maximum depth of %d",
                kCARemoteSceneMaxDepth);
    }

    if (writer->layerCount >= kCARemoteSceneMaxLayers) {
        return CARemoteSceneError(
                writer->error, @"layer tree exceeds the maximum of %d layers",
                kCARemoteSceneMaxLayers);
    }
    writer->layerCount++;

    if (![layer isKindOfClass: [CALayer class]]) {
        return CARemoteSceneError(writer->error,
                                  @"layer tree contains a non-CALayer object");
    }

    if (!CARemoteSceneCheckLayerRepresentable(writer, layer))
        return NO;

    contents = [layer contents];
    if (contents != nil) {
        Class imageClass = NSClassFromString(@"O2Image");

        if (imageClass == Nil || ![contents isKindOfClass: imageClass]) {
            /* This includes any future IOSurface/stage-manager object.  This
             * QuartzCore has no IOSurface contents implementation at all, so
             * there is no pixel path to read it through. */
            return CARemoteSceneError(
                    writer->error,
                    @"layer contents of class %@ are not a directly readable "
                    @"CGImage (IOSurface contents are unsupported)",
                    NSStringFromClass([contents class]));
        }
        contentsKind = kCARemoteContentsImage;
    }

    minificationFilter = [layer minificationFilter];
    magnificationFilter = [layer magnificationFilter];

    if (minificationFilter != nil &&
        ![minificationFilter isKindOfClass: [NSString class]]) {
        return CARemoteSceneError(writer->error,
                                  @"layer minification filter is not a string");
    }
    if (magnificationFilter != nil &&
        ![magnificationFilter isKindOfClass: [NSString class]]) {
        return CARemoteSceneError(writer->error,
                                  @"layer magnification filter is not a string");
    }

    if ([layer opaque])
        flags |= kCARemoteLayerFlagOpaque;
    if (minificationFilter != nil)
        flags |= kCARemoteLayerFlagHasMinificationFilter;
    if (magnificationFilter != nil)
        flags |= kCARemoteLayerFlagHasMagnificationFilter;

    if (!CARemoteSceneWriteU32(writer, flags) ||
        !CARemoteSceneWriteU8(writer, contentsKind)) {
        return NO;
    }

    if (contentsKind == kCARemoteContentsImage &&
        !CARemoteSceneWriteImage(writer, (CGImageRef)contents)) {
        return NO;
    }

    if (!CARemoteSceneWritePoint(writer, [layer anchorPoint]) ||
        !CARemoteSceneWritePoint(writer, [layer position]) ||
        !CARemoteSceneWriteRect(writer, [layer bounds]) ||
        !CARemoteSceneWriteDouble(writer, (double)[layer opacity]) ||
        !CARemoteSceneWriteTransform(writer, [layer transform]) ||
        !CARemoteSceneWriteTransform(writer, [layer sublayerTransform])) {
        return NO;
    }

    if (minificationFilter != nil &&
        !CARemoteSceneWriteString(writer, minificationFilter)) {
        return NO;
    }
    if (magnificationFilter != nil &&
        !CARemoteSceneWriteString(writer, magnificationFilter)) {
        return NO;
    }

    if (!CARemoteSceneWriteAnimations(writer, layer))
        return NO;

    sublayers = [layer sublayers];
    if (sublayers == nil)
        sublayers = [NSArray array];

    sublayerCount = [sublayers count];
    if (sublayerCount > kCARemoteSceneMaxLayers) {
        return CARemoteSceneError(
                writer->error, @"layer has %lu sublayers; the limit is %d",
                (unsigned long)sublayerCount, kCARemoteSceneMaxLayers);
    }

    if (!CARemoteSceneWriteU32(writer, (uint32_t)sublayerCount))
        return NO;

    for (i = 0; i < sublayerCount; i++) {
        CALayer *child = [sublayers objectAtIndex: i];

        if (![child isKindOfClass: [CALayer class]]) {
            return CARemoteSceneError(
                    writer->error,
                    @"layer sublayers contain a non-CALayer object");
        }

        if (!CARemoteSceneWriteLayer(writer, child, depth + 1))
            return NO;
    }

    return YES;
}

#pragma mark - Layer decoding

static CALayer *CARemoteSceneReadLayer(CARemoteSceneReader *reader,
                                       NSData *sceneData,
                                       NSUInteger depth,
                                       NSUInteger *layerCount) {
    CALayer *layer = nil;
    CGImageRef image = NULL;
    NSMutableArray *sublayers = nil;
    CARemoteLayerDescription description;
    uint32_t flags = 0;
    uint8_t contentsKind = 0;
    uint32_t animationCount = 0;
    uint32_t sublayerCount = 0;
    uint32_t i;
    double opacity = 0;

    memset(&description, 0, sizeof(description));

    if (depth > kCARemoteSceneMaxDepth) {
        CARemoteSceneError(reader->error,
                           @"remote scene layer tree exceeds the maximum depth");
        return nil;
    }

    if (*layerCount >= kCARemoteSceneMaxLayers) {
        CARemoteSceneError(reader->error,
                           @"remote scene exceeds the maximum layer count");
        return nil;
    }
    (*layerCount)++;

    if (!CARemoteSceneReadU32(reader, &flags)) {
        return nil;
    }
    if ((flags & ~kCARemoteLayerFlagKnownMask) != 0) {
        CARemoteSceneError(reader->error,
                           @"remote scene layer has unknown flags 0x%08x",
                           flags);
        return nil;
    }

    if (!CARemoteSceneReadU8(reader, &contentsKind)) {
        return nil;
    }
    if (contentsKind > kCARemoteContentsImage) {
        CARemoteSceneError(reader->error,
                           @"remote scene layer has an unknown contents kind %u",
                           (unsigned)contentsKind);
        return nil;
    }

    if (contentsKind == kCARemoteContentsImage) {
        image = CARemoteSceneReadImage(reader, sceneData);
        if (image == NULL)
            return nil;
        description.contents = (id)image;
    }

    if (!CARemoteSceneReadPoint(reader, &description.anchorPoint) ||
        !CARemoteSceneReadPoint(reader, &description.position) ||
        !CARemoteSceneReadRect(reader, &description.bounds) ||
        !CARemoteSceneReadDouble(reader, &opacity) ||
        !CARemoteSceneReadTransform(reader, &description.transform) ||
        !CARemoteSceneReadTransform(reader, &description.sublayerTransform)) {
        goto fail;
    }
    description.opacity = (CGFloat)opacity;
    description.opaque = (flags & kCARemoteLayerFlagOpaque) != 0;

    if (flags & kCARemoteLayerFlagHasMinificationFilter) {
        description.minificationFilter = CARemoteSceneReadString(reader);
        if (description.minificationFilter == nil)
            goto fail;
    }
    if (flags & kCARemoteLayerFlagHasMagnificationFilter) {
        description.magnificationFilter = CARemoteSceneReadString(reader);
        if (description.magnificationFilter == nil)
            goto fail;
    }

    layer = [[CALayer alloc] init];
    if (layer == nil) {
        CARemoteSceneError(reader->error,
                           @"unable to create the decoded layer");
        goto fail;
    }

    [layer _carRemoteSceneApplyDescription: &description];

    /* The layer retained everything it needs. */
    if (image != NULL) {
        CGImageRelease(image);
        image = NULL;
    }
    description.contents = nil;
    [description.minificationFilter release];
    description.minificationFilter = nil;
    [description.magnificationFilter release];
    description.magnificationFilter = nil;

    if (!CARemoteSceneReadU32(reader, &animationCount))
        goto fail;
    if (animationCount > kCARemoteSceneMaxAnimationsPerLayer ||
        animationCount > (reader->length - reader->offset) /
                                 kCARemoteAnimationMinimumEncodedBytes) {
        CARemoteSceneError(reader->error,
                           @"remote scene animation count is out of bounds");
        goto fail;
    }

    for (i = 0; i < animationCount; i++) {
        NSString *key = nil;
        CAAnimation *animation = CARemoteSceneReadAnimation(reader, &key);
        if (animation == nil)
            goto fail;

        [layer _carRemoteSceneAddAnimation: animation forKey: key];
        [animation release];
        [key release];
    }

    if (!CARemoteSceneReadU32(reader, &sublayerCount))
        goto fail;

    if (sublayerCount > (reader->length - reader->offset) /
                                kCARemoteLayerMinimumEncodedBytes ||
        sublayerCount > kCARemoteSceneMaxLayers - *layerCount) {
        CARemoteSceneError(reader->error,
                           @"remote scene sublayer count is out of bounds");
        goto fail;
    }

    sublayers = [[NSMutableArray alloc] initWithCapacity: sublayerCount];

    for (i = 0; i < sublayerCount; i++) {
        CALayer *child =
                CARemoteSceneReadLayer(reader, sceneData, depth + 1, layerCount);
        if (child == nil)
            goto fail;

        [sublayers addObject: child];
        [child release];
    }

    [layer _carRemoteSceneAttachSublayers: sublayers];
    [sublayers release];
    sublayers = nil;

    return layer;

fail:
    if (image != NULL)
        CGImageRelease(image);
    [description.minificationFilter release];
    [description.magnificationFilter release];
    [sublayers release];
    [layer release];
    return nil;
}

#pragma mark - Public entry points

static BOOL CARemoteSceneWriteHeader(CARemoteSceneWriter *writer,
                                     uint16_t flags) {
    return CARemoteSceneWriteU32(writer, kCARemoteSceneMagic) &&
           CARemoteSceneWriteU16(writer, kCARemoteSceneVersion) &&
           CARemoteSceneWriteU16(writer, flags) &&
           CARemoteSceneWriteU32(writer, 0) &&
           CARemoteSceneWriteU64(writer, 0);
}

static void CARemoteScenePatchPayloadLength(NSMutableData *data) {
    uint8_t *bytes = (uint8_t *)[data mutableBytes];
    uint64_t payload = (uint64_t)([data length] - kCARemoteSceneHeaderSize);
    NSUInteger i;

    for (i = 0; i < 8; i++)
        bytes[12 + i] = (uint8_t)((payload >> (8 * i)) & 0xFFu);
}

extern "C" {

NSData *CARemoteSceneCreateData(CALayer *root, NSString **error) {
    CARemoteSceneWriter writer;
    uint16_t flags = 0;
    BOOL success;

    if (error != NULL)
        *error = nil;

    if (root != nil && ![root isKindOfClass: [CALayer class]]) {
        CARemoteSceneError(error, @"scene root is not a CALayer");
        return nil;
    }

    writer.data = [[NSMutableData alloc] init];
    writer.error = error;
    writer.layerCount = 0;

    if (root != nil)
        flags |= kCARemoteSceneFlagRootPresent;

    success = CARemoteSceneWriteHeader(&writer, flags);
    if (success && root != nil)
        success = CARemoteSceneWriteLayer(&writer, root, 0);

    if (!success) {
        [writer.data release];
        return nil;
    }

    CARemoteScenePatchPayloadLength(writer.data);
    return writer.data;
}

BOOL CARemoteSceneDecode(NSData *data, CALayer **root, NSString **error) {
    CARemoteSceneReader reader;
    uint32_t magic = 0;
    uint16_t version = 0;
    uint16_t flags = 0;
    uint32_t reserved = 0;
    uint64_t payloadLength = 0;
    NSUInteger layerCount = 0;
    CALayer *layer = nil;

    if (root != NULL)
        *root = nil;
    if (error != NULL)
        *error = nil;

    if (root == NULL)
        return CARemoteSceneError(error, @"no destination for the scene root");

    if (data == nil)
        return CARemoteSceneError(error, @"remote scene data is nil");

    if ([data length] < kCARemoteSceneHeaderSize)
        return CARemoteSceneError(error, @"remote scene header is truncated");

    if ([data length] > kCARemoteSceneMaxBytes) {
        return CARemoteSceneError(
                error, @"remote scene exceeds the %lu byte transport limit",
                (unsigned long)kCARemoteSceneMaxBytes);
    }

    reader.bytes = (const uint8_t *)[data bytes];
    reader.length = [data length];
    reader.offset = 0;
    reader.error = error;

    if (reader.bytes == NULL)
        return CARemoteSceneError(error, @"remote scene has no bytes");

    if (!CARemoteSceneReadU32(&reader, &magic) ||
        !CARemoteSceneReadU16(&reader, &version) ||
        !CARemoteSceneReadU16(&reader, &flags) ||
        !CARemoteSceneReadU32(&reader, &reserved) ||
        !CARemoteSceneReadU64(&reader, &payloadLength)) {
        return NO;
    }

    if (magic != (uint32_t)kCARemoteSceneMagic)
        return CARemoteSceneError(error, @"remote scene magic does not match");
    if (version != kCARemoteSceneVersion) {
        return CARemoteSceneError(
                error, @"remote scene version %u is not supported",
                (unsigned)version);
    }
    if ((flags & ~(uint16_t)kCARemoteSceneFlagRootPresent) != 0)
        return CARemoteSceneError(error, @"remote scene has unknown flags");
    if (reserved != 0)
        return CARemoteSceneError(error, @"remote scene header is not empty");
    if (payloadLength != (uint64_t)(reader.length - kCARemoteSceneHeaderSize))
        return CARemoteSceneError(error, @"remote scene payload size mismatch");

    if ((flags & kCARemoteSceneFlagRootPresent) == 0) {
        if (payloadLength != 0) {
            return CARemoteSceneError(
                    error, @"empty remote scene carries a payload");
        }
        return YES;
    }

    if (payloadLength == 0)
        return CARemoteSceneError(error, @"remote scene root is missing");

    layer = CARemoteSceneReadLayer(&reader, data, 0, &layerCount);
    if (layer == nil)
        return NO;

    if (reader.offset != reader.length) {
        [layer release];
        return CARemoteSceneError(error, @"remote scene has trailing bytes");
    }

    *root = layer;
    return YES;
}

} /* extern "C" */
