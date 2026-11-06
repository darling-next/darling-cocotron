/* Darling's source-built remote layer transport. Not Apple's render wire protocol.
 *
 * Reuse review: darlinghq/darling-cocotron at 62fd1584 and the reviewed
 * VibeDarling tree provide forwarding stubs, not a context/host implementation.
 * WebKit's Platform/cocoa/LayerHostingContext.mm and Chromium's
 * ui/base/cocoa/remote_layer_api.h describe consumers of Apple's closed provider;
 * neither supplies its scene encoding or render server. This implementation
 * therefore connects source-built Darling peers through its own bounded scene
 * format and reuses Cocotron's renderer, rather than deploying native code.
 */
#pragma once

#import <Foundation/Foundation.h>
#import <QuartzCore/CALayer.h>
#include <mach/mach.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* A nil root is a valid empty scene. Encoding/decoding never executes client code
 * in the receiving process. Returned data and layers have +1 ownership. */
NSData *CARemoteSceneCreateData(CALayer *root, NSString **error);
BOOL CARemoteSceneDecode(NSData *data, CALayer **root, NSString **error);

/* The shared server owns all receive rights. Registration returns a unique ID
 * in that server and a send capability for just that context. The caller owns
 * the returned send right. Publish is acknowledged only after scene decoding.
 * Invalidate consumes the capability; dropping its last sender also retires
 * the context, including when its owning process exits. */
mach_port_t CARemoteServerPort(void);
kern_return_t CARemoteContextCreate(mach_port_t server, uint32_t *identifier,
                                    mach_port_t *context);
kern_return_t CARemoteContextPublish(mach_port_t context, NSData *data);
void CARemoteContextInvalidate(mach_port_t context);
CALayer *CARemoteCopyLayer(uint32_t identifier);

/* Called by the existing transaction boundary, not by the server decoder. */
void CARemoteCommitContexts(void);
void CARemoteTransactionLock(void);
void CARemoteTransactionUnlock(void);
__attribute__((visibility("hidden"))) void CARenderServerRecordFrame(void);

#ifdef __cplusplus
}
class CARemoteTransactionGuard {
public:
    CARemoteTransactionGuard() { CARemoteTransactionLock(); }
    ~CARemoteTransactionGuard() { CARemoteTransactionUnlock(); }
    CARemoteTransactionGuard(const CARemoteTransactionGuard &) = delete;
    CARemoteTransactionGuard &operator=(const CARemoteTransactionGuard &) = delete;
};
#endif

@interface CALayer (RemoteRendering)
- (id)_remoteContext;
- (void)_setRemoteContext:(id)context;
- (void)_remoteLayerChanged;
- (CALayer *)_copyHostedLayer;
@end
