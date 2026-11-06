/* This file is part of Darling, licensed under GPL-3.0-or-later. */
#import <QuartzCore/CARemoteLayerServer.h>
#import <QuartzCore/CARemoteLayerClient.h>
#import <QuartzCore/CAContext.h>
#import "CARemoteLayerInternal.h"

@interface CARemoteLayerServer (Private)
- (instancetype)_init;
@end

@implementation CARemoteLayerServer

+ (CARemoteLayerServer *)sharedServer {
    static CARemoteLayerServer *server;
    @synchronized(self) {
        if (!server)
            server = [[self alloc] _init];
        return server;
    }
}

- (instancetype)_init {
    self = [super init];
    if (self && !CARemoteServerPort()) {
        [self release];
        return nil;
    }
    return self;
}

- (mach_port_t)serverPort {
    return CARemoteServerPort();
}

- (instancetype)init {
    [self release];
    return nil;
}
@end

@implementation CARemoteLayerClient

- (instancetype)initWithServerPort:(mach_port_t)port {
    self = [super init];
    if (self) {
        _impl = [[CAContext remoteContextWithOptions:
            [NSDictionary dictionaryWithObject:[NSNumber numberWithUnsignedInt:port]
                                        forKey:@"port_number"]] retain];
        if (!_impl) {
            [self release];
            return nil;
        }
    }
    return self;
}

- (CAContext *)context { return _impl; }
- (uint32_t)clientId { return [_impl contextId]; }
- (CALayer *)layer { return [_impl layer]; }
- (void)setLayer:(CALayer *)layer { [_impl setLayer:layer]; }
- (void)invalidate { [_impl invalidate]; }

- (void)dealloc {
    [_impl invalidate];
    [_impl release];
    [super dealloc];
}

@end
