#import <Foundation/NSDictionary.h>
#import <QuartzCore/CAAnimation.h>
#import <QuartzCore/CALayer.h>
#import <QuartzCore/CALayerContext.h>
#import <QuartzCore/CATransaction.h>
#import <QuartzCore/CAContext.h>
#import <QuartzCore/CALayerHost.h>
#import "CARemoteLayerInternal.h"
#import "CALayerInternal.h"

NSString *const kCAFilterLinear = @"linear";
NSString *const kCAFilterNearest = @"nearest";
NSString *const kCAFilterTrilinear = @"trilinear";

NSString *const kCAGravityResizeAspect = @"resizeAspect";
NSString *const kCAGravityResizeAspectFill = @"resizeAspectFill";

NSString *const kCAGravityCenter = @"center";
NSString *const kCAGravityTop = @"top";
NSString *const kCAGravityBottom = @"bottom";
NSString *const kCAGravityLeft = @"left";
NSString *const kCAGravityRight = @"right";
NSString *const kCAGravityTopLeft = @"topLeft";
NSString *const kCAGravityTopRight = @"topRight";
NSString *const kCAGravityBottomLeft = @"bottomLeft";
NSString *const kCAGravityBottomRight = @"bottomRight";
NSString *const kCAGravityResize = @"resize";

NSString *const kCAOnOrderIn = @"onOrderIn";
NSString *const kCAOnOrderOut = @"onOrderOut";
NSString *const kCATransition = @"transition";

NSString *const kCAContentsFormatRGBA8Uint = @"RGBA8";
NSString *const kCAContentsFormatRGBA16Float = @"RGBAh";
NSString *const kCAContentsFormatGray8Uint = @"Gray8";

@implementation CALayer

+ layer {
    return [[[self alloc] init] autorelease];
}


+ (CALayer *)layerWithRemoteClientId:(uint32_t)identifier {
    CALayerHost *host = [CALayerHost layer];
    [host setContextId:identifier];
    return host;
}

- (id)_remoteContext {
    return _remoteContext;
}

- (void)_setRemoteContext:(id)context {
    if (_remoteContext == context)
        return;
    CARemoteTransactionGuard guard;
    if (context && _remoteContext && _remoteContext != context)
        [NSException raise:NSInvalidArgumentException
                    format:@"Layer already belongs to a remote context"];
    for (CALayer *child in _sublayers)
        [child _setRemoteContext:context];
    _remoteContext = context;
}

- (void)_remoteLayerChanged {
    [_remoteContext _markDirty];
}

- (CALayer *)_copyHostedLayer {
    return nil;
}
- (CALayerContext *) _context {
    return _context;
}

- (void) _setContext: (CALayerContext *) context {
    CARemoteTransactionGuard guard;
    if (_context != context) {
        [_context deleteTextureId: _textureId];
        [_textureId release];
        _textureId = nil;
    }

    _context = context;
    [_sublayers makeObjectsPerformSelector: @selector(_setContext:)
                                withObject: context];
}

- (CALayer *) superlayer {
    return _superlayer;
}

- (NSArray *) sublayers {
    return _sublayers;
}

- (void) setSublayers: (NSArray *) sublayers {
    CARemoteTransactionGuard guard;
    for (CALayer *child in sublayers) {
        if (![child isKindOfClass:[CALayer class]])
            [NSException raise:NSInvalidArgumentException format:@"Expected a CALayer sublayer"];
        for (CALayer *ancestor = self; ancestor; ancestor = ancestor->_superlayer)
            if (ancestor == child)
                [NSException raise:NSInvalidArgumentException format:@"Cyclic layer tree"];
        if (child->_remoteContext && child->_remoteContext != _remoteContext)
            [NSException raise:NSInvalidArgumentException
                        format:@"Sublayer belongs to a different remote context"];
    }
    NSArray *replacement = [sublayers copy];
    for (CALayer *child in _sublayers) {
        child->_superlayer = nil;
        [child _setRemoteContext:nil];
    }
    for (CALayer *child in replacement)
        [child removeFromSuperlayer];
    [_sublayers release];
    _sublayers = replacement;
    [_sublayers makeObjectsPerformSelector:@selector(_setSuperLayer:) withObject:self];
    [_sublayers makeObjectsPerformSelector:@selector(_setContext:) withObject:_context];
    [_sublayers makeObjectsPerformSelector:@selector(_setRemoteContext:) withObject:_remoteContext];
    [self _remoteLayerChanged];
}

- (id<CALayerDelegate>) delegate {
    return _delegate;
}

- (void) setDelegate: (id<CALayerDelegate>)value {
    _delegate = value;
}

- (CGPoint) anchorPoint {
    return _anchorPoint;
}

- (void) setAnchorPoint: (CGPoint) value {
    CARemoteTransactionGuard guard;
    _anchorPoint = value;
    [self _remoteLayerChanged];
}

- (CGPoint) position {
    return _position;
}

- (void) setPosition: (CGPoint) value {
    CARemoteTransactionGuard guard;
    CAAnimation *animation = [self animationForKey: @"position"];

    if (animation == nil && ![CATransaction disableActions]) {
        id action = [self actionForKey: @"position"];

        if (action != nil)
            [self addAnimation: action forKey: @"position"];
    }

    _position = value;
    [self _remoteLayerChanged];
}

- (CGRect) bounds {
    return _bounds;
}

- (void) setBounds: (CGRect) value {
    CARemoteTransactionGuard guard;
    CAAnimation *animation = [self animationForKey: @"bounds"];

    if (animation == nil && ![CATransaction disableActions]) {
        id action = [self actionForKey: @"bounds"];

        if (action != nil)
            [self addAnimation: action forKey: @"bounds"];
    }

    _bounds = value;
    [self _remoteLayerChanged];
}

- (CGRect) frame {
    CGRect result;

    result.size = _bounds.size;
    result.origin.x = _position.x - result.size.width * _anchorPoint.x;
    result.origin.y = _position.y - result.size.height * _anchorPoint.y;

    return result;
}

- (void) setFrame: (CGRect) value {

    CARemoteTransactionGuard guard;
    CGPoint position;

    position.x = value.origin.x + value.size.width * _anchorPoint.x;
    position.y = value.origin.y + value.size.height * _anchorPoint.y;

    [self setPosition: position];

    CGRect bounds = _bounds;

    bounds.size = value.size;

    [self setBounds: bounds];
}

- (float) opacity {
    return _opacity;
}

- (void) setOpacity: (float) value {
    CARemoteTransactionGuard guard;
    CAAnimation *animation = [self animationForKey: @"opacity"];

    if (animation == nil && ![CATransaction disableActions]) {
        id action = [self actionForKey: @"opacity"];

        if (action != nil)
            [self addAnimation: action forKey: @"opacity"];
    }

    _opacity = value;
    [self _remoteLayerChanged];
}

- (BOOL) opaque {
    return _opaque;
}

- (void) setOpaque: (BOOL) value {
    CARemoteTransactionGuard guard;
    _opaque = value;
    [self _remoteLayerChanged];
}

- (id) contents {
    return _contents;
}

- (void) setContents: (id) value {
    CARemoteTransactionGuard guard;
    value = [value retain];
    [_contents release];
    _contents = value;
    [self _remoteLayerChanged];
}

- (CATransform3D) transform {
    return _transform;
}

- (void) setTransform: (CATransform3D) value {
    CARemoteTransactionGuard guard;
    _transform = value;
    [self _remoteLayerChanged];
}

- (CATransform3D) sublayerTransform {
    return _sublayerTransform;
}

- (void) setSublayerTransform: (CATransform3D) value {
    CARemoteTransactionGuard guard;
    _sublayerTransform = value;
    [self _remoteLayerChanged];
}

- (NSString *) minificationFilter {
    return _minificationFilter;
}

- (void) setMinificationFilter: (NSString *) value {
    CARemoteTransactionGuard guard;
    value = [value copy];
    [_minificationFilter release];
    _minificationFilter = value;
    [self _remoteLayerChanged];
}

- (NSString *) magnificationFilter {
    return _magnificationFilter;
}

- (void) setMagnificationFilter: (NSString *) value {
    CARemoteTransactionGuard guard;
    value = [value copy];
    [_magnificationFilter release];
    _magnificationFilter = value;
    [self _remoteLayerChanged];
}

- init {
    _superlayer = nil;
    _sublayers = [NSArray new];
    _delegate = nil;
    _anchorPoint = CGPointMake(0.5, 0.5);
    _position = CGPointZero;
    _bounds = CGRectZero;
    _opacity = 1.0;
    _opaque = YES;
    _contents = nil;
    _transform = CATransform3DIdentity;
    _sublayerTransform = CATransform3DIdentity;
    _minificationFilter = kCAFilterLinear;
    _magnificationFilter = kCAFilterLinear;
    _animations = [[NSMutableDictionary alloc] init];
    return self;
}

- (void) dealloc {
    for (CALayer *child in _sublayers) {
        child->_superlayer = nil;
        [child _setRemoteContext:nil];
    }
    [_sublayers release];
    [_animations release];
    [_minificationFilter release];
    [_magnificationFilter release];
    [_contents release];
    [_textureId release];
    [super dealloc];
}

- (void) _setSuperLayer: (CALayer *) parent {
    _superlayer = parent;
}

- (void) _removeSublayer: (CALayer *) child {
    NSMutableArray *layers = [_sublayers mutableCopy];
    [layers removeObjectIdenticalTo: child];
    [self setSublayers: layers];
    [layers release];
}

- (void) addSublayer: (CALayer *) layer {
    CARemoteTransactionGuard guard;
    if (!layer)
        [NSException raise:NSInvalidArgumentException format:@"Expected a CALayer"];
    for (CALayer *ancestor = self; ancestor; ancestor = ancestor->_superlayer)
        if (ancestor == layer)
            [NSException raise:NSInvalidArgumentException format:@"Cyclic layer tree"];
    if (layer->_remoteContext && !layer->_superlayer)
        [NSException raise:NSInvalidArgumentException
                    format:@"Detach the remote context before reparenting its root"];
    [layer removeFromSuperlayer];
    [self setSublayers: [_sublayers arrayByAddingObject: layer]];
}

- (void) replaceSublayer: (CALayer *) layer with: (CALayer *) other {
    CARemoteTransactionGuard guard;
    NSMutableArray *layers = [_sublayers mutableCopy];
    NSUInteger index = [_sublayers indexOfObjectIdenticalTo: layer];

    [layers replaceObjectAtIndex: index withObject: other];

    [self setSublayers: layers];
    [layers release];

    layer->_superlayer = nil;
}

- (void) display {
    if ([_delegate respondsToSelector: @selector(displayLayer:)])
        [_delegate displayLayer: self];
    else {
#if 0

#warning create bitmap context

    [self drawInContext:context];
    _contents=image;
    [self setContents:image];
#endif
    }
}

- (void) displayIfNeeded {
}

- (void) drawInContext: (CGContextRef) context {
    if ([_delegate respondsToSelector: @selector(drawLayer:inContext:)])
        [_delegate drawLayer: self inContext: context];
}

static void renderLayerToContext(CALayer *layer, CGContextRef context,
                                 CFTimeInterval time, BOOL root) {
    CGRect bounds = CAInterpolateRectInLayerKey(layer, @"bounds", time);
    CGFloat opacity = CAInterpolateFloatInLayerKey(layer, @"opacity", time);
    if (opacity <= 0)
        return;
    if (opacity > 1)
        opacity = 1;
    CALayer *hosted = [layer _copyHostedLayer];
    BOOL group = opacity < 1 && ([[layer sublayers] count] || hosted);
    CGContextSaveGState(context);
    if (!root) {
        CGPoint position = CAInterpolatePointInLayerKey(layer, @"position", time);
        CGPoint anchor = CAInterpolatePointInLayerKey(layer, @"anchorPoint", time);
        CGContextTranslateCTM(context, position.x, position.y);
        CATransform3D transform = [layer transform];
        CGContextConcatCTM(context, CGAffineTransformMake(transform.m11, transform.m12,
            transform.m21, transform.m22, transform.m41, transform.m42));
        CGContextTranslateCTM(context, -bounds.size.width * anchor.x,
                              -bounds.size.height * anchor.y);
    }
    CGContextTranslateCTM(context, -bounds.origin.x, -bounds.origin.y);
    CGContextSetAlpha(context, opacity);
    if (group)
        CGContextBeginTransparencyLayer(context, NULL);
    CGImageRef image = (CGImageRef)[layer contents];
    if (image)
        CGContextDrawImage(context, bounds, image);
    CATransform3D transform = [layer sublayerTransform];
    CGContextConcatCTM(context, CGAffineTransformMake(transform.m11, transform.m12,
        transform.m21, transform.m22, transform.m41, transform.m42));
    for (CALayer *child in [layer sublayers])
        renderLayerToContext(child, context, time, NO);
    if (hosted) {
        CAStartAnimationsInLayer(hosted, time);
        renderLayerToContext(hosted, context, time, YES);
        [hosted release];
    }
    if (group)
        CGContextEndTransparencyLayer(context);
    CGContextRestoreGState(context);
}

- (void)renderInContext:(CGContextRef)context {
    CARemoteTransactionGuard guard;
    CFTimeInterval time = CACurrentMediaTime();
    CAStartAnimationsInLayer(self, time);
    renderLayerToContext(self, context, time, YES);
    CARenderServerRecordFrame();
}

- (BOOL) needsDisplay {
    return _needsDisplay;
}

- (void) removeFromSuperlayer {
    CARemoteTransactionGuard guard;
    if (!_superlayer)
        return;
    [_superlayer _removeSublayer: self];
    _superlayer = nil;
    [self _setContext: nil];
    [self _setRemoteContext:nil];
}

- (void) setNeedsDisplay {
    _needsDisplay = YES;
}

- (void) setNeedsDisplayInRect: (CGRect) rect {
    _needsDisplay = YES;
}

- (void) addAnimation: (CAAnimation *) animation forKey: (NSString *) key {
    CARemoteTransactionGuard guard;
    if (_context == nil && _remoteContext == nil)
        return;

    [_animations setObject: animation forKey: key];
    [_context startTimerIfNeeded];
    [self _remoteLayerChanged];
}

- (CAAnimation *) animationForKey: (NSString *) key {
    return [_animations objectForKey: key];
}

- (void) removeAllAnimations {
    CARemoteTransactionGuard guard;
    [_animations removeAllObjects];
    [self _remoteLayerChanged];
}

- (void) removeAnimationForKey: (NSString *) key {
    CARemoteTransactionGuard guard;
    [_animations removeObjectForKey: key];
    [self _remoteLayerChanged];
}

- (NSArray *) animationKeys {
    return [_animations allKeys];
}

- valueForKey: (NSString *) key {
    // FIXME: KVC appears broken for structs

    if ([key isEqualToString: @"bounds"])
        return [NSValue valueWithRect: _bounds];
    if ([key isEqualToString: @"frame"])
        return [NSValue valueWithRect: [self frame]];

    return [super valueForKey: key];
}

- (id<CAAction>) actionForKey: (NSString *) key {
    CABasicAnimation *basic = [CABasicAnimation animationWithKeyPath: key];

    [basic setFromValue: [self valueForKey: key]];

    return basic;
}

- (NSNumber *) _textureId {
    return _textureId;
}

- (void) _setTextureId: (NSNumber *) value {
    value = [value copy];
    [_textureId release];
    _textureId = value;
}

@end
