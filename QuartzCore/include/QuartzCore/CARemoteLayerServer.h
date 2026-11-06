#import <Foundation/NSObject.h>
#include <mach/mach.h>

@interface CARemoteLayerServer : NSObject
+ (CARemoteLayerServer *)sharedServer;
@property(readonly) mach_port_t serverPort;
@end
