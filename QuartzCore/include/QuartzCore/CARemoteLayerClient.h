#import <Foundation/NSObject.h>
#include <mach/mach.h>
#include <stdint.h>

@class CALayer, CAContext;

@interface CARemoteLayerClient : NSObject {
    CAContext *_impl;
}
- (instancetype)initWithServerPort:(mach_port_t)port;
@property(readonly) uint32_t clientId;
@property(retain) CALayer *layer;
@property(readonly) CAContext *context;
- (void)invalidate;
@end
