/* Darling-to-Darling scene IPC, deliberately not the native QuartzCore wire
 * protocol. No reusable native implementation exists in the vendored tree. */
#import "CARemoteLayerInternal.h"
#include <mach/notify.h>
#include <pthread.h>
#include <unistd.h>
#include <map>
#include <atomic>
#include <new>
#include <stddef.h>
#include <string.h>

namespace {
const mach_msg_id_t Register = 0x43415201;
const mach_msg_id_t Publish = 0x43415202;
const mach_msg_id_t Invalidate = 0x43415203;
const mach_msg_id_t Reply = 0x43415204;
const size_t MaxScene = 256u * 1024u * 1024u;
const mach_msg_timeout_t Timeout = 5000;
const pid_t OriginalProcess = getpid();
struct Request { mach_msg_header_t header; };
struct SceneRequest {
    mach_msg_header_t header;
    mach_msg_body_t body;
    mach_msg_ool_descriptor_t data;
};
struct Response {
    mach_msg_header_t header;
    kern_return_t result;
};
struct RegistrationResponse {
    mach_msg_header_t header;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t capability;
    kern_return_t result;
    uint32_t identifier;
};
struct Context {
    uint32_t identifier;
    mach_port_t port;
    mach_port_t notification;
    CALayer *layer;
};
pthread_once_t Once = PTHREAD_ONCE_INIT;
pthread_mutex_t Lock = PTHREAD_MUTEX_INITIALIZER;
mach_port_t PublicPort = MACH_PORT_NULL;
mach_port_t PortSet = MACH_PORT_NULL;
std::atomic<bool> ReceiverFailed(false);
uint64_t NextIdentifier = 1;
std::map<mach_port_t, Context *> Contexts;
std::map<mach_port_t, Context *> Notifications;
std::map<uint32_t, Context *> Identifiers;

void destroyContext(Context *context) {
    pthread_mutex_lock(&Lock);
    Identifiers.erase(context->identifier);
    CALayer *layer = context->layer;
    context->layer = nil;
    pthread_mutex_unlock(&Lock);
    Contexts.erase(context->port);
    Notifications.erase(context->notification);
    mach_port_destroy(mach_task_self(), context->port);
    mach_port_destroy(mach_task_self(), context->notification);
    [layer release];
    delete context;
}

bool hasReply(const mach_msg_header_t *header) {
    return MACH_MSGH_BITS_REMOTE(header->msgh_bits) == MACH_MSG_TYPE_PORT_SEND_ONCE &&
        MACH_PORT_VALID(header->msgh_remote_port);
}

void sendResponse(mach_msg_header_t *request, kern_return_t result) {
    Response response = {};
    response.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0);
    response.header.msgh_remote_port = request->msgh_remote_port;
    response.header.msgh_size = sizeof(response);
    response.header.msgh_id = Reply;
    response.result = result;
    request->msgh_remote_port = MACH_PORT_NULL;
    if (mach_msg(&response.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT,
                 sizeof(response), 0, MACH_PORT_NULL, Timeout, MACH_PORT_NULL) != KERN_SUCCESS)
        mach_msg_destroy(&response.header);
}

void registerContext(mach_msg_header_t *request) {
    RegistrationResponse response = {};
    response.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0) | MACH_MSGH_BITS_COMPLEX;
    response.header.msgh_remote_port = request->msgh_remote_port;
    request->msgh_remote_port = MACH_PORT_NULL;
    response.header.msgh_size = sizeof(response);
    response.header.msgh_id = Reply;
    response.body.msgh_descriptor_count = 1;
    response.capability.type = MACH_MSG_PORT_DESCRIPTOR;
    response.capability.disposition = MACH_MSG_TYPE_MOVE_SEND;
    response.result = KERN_RESOURCE_SHORTAGE;
    Context *context = new (std::nothrow) Context{};
    if (context && NextIdentifier <= UINT32_MAX) {
        context->identifier = (uint32_t)NextIdentifier++;
        kern_return_t kr = mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &context->port);
        if (kr == KERN_SUCCESS)
            kr = mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &context->notification);
        if (kr == KERN_SUCCESS)
            kr = mach_port_move_member(mach_task_self(), context->port, PortSet);
        if (kr == KERN_SUCCESS)
            kr = mach_port_move_member(mach_task_self(), context->notification, PortSet);
        if (kr == KERN_SUCCESS)
            kr = mach_port_insert_right(mach_task_self(), context->port, context->port, MACH_MSG_TYPE_MAKE_SEND);
        mach_port_t previous = MACH_PORT_NULL;
        if (kr == KERN_SUCCESS)
            kr = mach_port_request_notification(mach_task_self(), context->port,
                MACH_NOTIFY_NO_SENDERS, 1, context->notification, MACH_MSG_TYPE_MAKE_SEND_ONCE, &previous);
        if (MACH_PORT_VALID(previous)) mach_port_deallocate(mach_task_self(), previous);
        if (kr == KERN_SUCCESS) {
            Contexts[context->port] = context;
            Notifications[context->notification] = context;
            pthread_mutex_lock(&Lock);
            Identifiers[context->identifier] = context;
            pthread_mutex_unlock(&Lock);
            response.result = KERN_SUCCESS;
            response.identifier = context->identifier;
            response.capability.name = context->port;
            context = NULL;
        } else response.result = kr;
    }
    if (context) {
        if (MACH_PORT_VALID(context->port)) mach_port_destroy(mach_task_self(), context->port);
        if (MACH_PORT_VALID(context->notification)) mach_port_destroy(mach_task_self(), context->notification);
        delete context;
    }
    /* MOVE_SEND transfers the only server-held sender. An unsuccessful send
     * destroys it below and thus also triggers private no-senders cleanup. */
    if (mach_msg(&response.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof(response),
                 0, MACH_PORT_NULL, Timeout, MACH_PORT_NULL) != KERN_SUCCESS)
        mach_msg_destroy(&response.header);
}
}

/* The decoder may retain this object through CGDataProvider. Its received OOL
 * mapping must outlive both the IPC message and the currently published tree. */
@interface CARemoteMappedData : NSData {
    void *_mapping;
    NSUInteger _mappingLength;
}
- (id)initWithMapping:(void *)mapping length:(NSUInteger)length;
@end
@implementation CARemoteMappedData
- (id)initWithMapping:(void *)mapping length:(NSUInteger)length {
    self = [super init];
    if (self) { _mapping = mapping; _mappingLength = length; }
    return self;
}
- (const void *)bytes { return _mapping; }
- (NSUInteger)length { return _mappingLength; }
- (id)copyWithZone:(NSZone *)zone { return [self retain]; }
- (void)dealloc {
    if (_mapping && _mappingLength)
        vm_deallocate(mach_task_self(), (vm_address_t)_mapping, _mappingLength);
    [super dealloc];
}
@end

namespace {
void handleMessage(mach_msg_header_t *header) {
    auto notification = Notifications.find(header->msgh_local_port);
    if (notification != Notifications.end()) {
        /* Only the kernel holds a send-once right to this private endpoint.
         * Context senders cannot forge notifications on their mutation port. */
        if (header->msgh_id == MACH_NOTIFY_NO_SENDERS &&
            !(header->msgh_bits & MACH_MSGH_BITS_COMPLEX) &&
            header->msgh_size == offsetof(mach_no_senders_notification_t, trailer))
            destroyContext(notification->second);
        return;
    }
    if (!hasReply(header)) return;
    if (header->msgh_local_port == PublicPort) {
        if (header->msgh_id == Register && header->msgh_size == sizeof(Request) &&
            !(header->msgh_bits & MACH_MSGH_BITS_COMPLEX)) registerContext(header);
        else sendResponse(header, KERN_INVALID_ARGUMENT);
        return;
    }
    auto found = Contexts.find(header->msgh_local_port);
    if (found == Contexts.end()) { sendResponse(header, KERN_INVALID_NAME); return; }
    Context *context = found->second;
    if (header->msgh_id == Invalidate && header->msgh_size == sizeof(Request) &&
        !(header->msgh_bits & MACH_MSGH_BITS_COMPLEX)) {
        destroyContext(context);
        sendResponse(header, KERN_SUCCESS);
        return;
    }
    if (header->msgh_id != Publish || header->msgh_size != sizeof(SceneRequest) ||
        !(header->msgh_bits & MACH_MSGH_BITS_COMPLEX)) {
        sendResponse(header, KERN_INVALID_ARGUMENT); return;
    }
    SceneRequest *request = (SceneRequest *)header;
    if (request->body.msgh_descriptor_count != 1 || request->data.type != MACH_MSG_OOL_DESCRIPTOR ||
        !request->data.address || !request->data.size || request->data.size > MaxScene) {
        sendResponse(header, KERN_INVALID_ARGUMENT); return;
    }
    CARemoteMappedData *data = [[CARemoteMappedData alloc] initWithMapping:request->data.address length:request->data.size];
    if (!data) { sendResponse(header, KERN_RESOURCE_SHORTAGE); return; }
    request->data.address = NULL;
    request->data.size = 0;
    CALayer *layer = nil;
    BOOL decoded = NO;
    @try { decoded = CARemoteSceneDecode(data, &layer, NULL); }
    @catch (id exception) { decoded = NO; }
    [data release];
    if (decoded) {
        pthread_mutex_lock(&Lock);
        CALayer *old = context->layer;
        context->layer = layer;
        pthread_mutex_unlock(&Lock);
        [old release];
    } else [layer release];
    sendResponse(header, decoded ? KERN_SUCCESS : KERN_INVALID_ARGUMENT);
}

void *receiveMessages(void *) {
    for (;;) {
        union { mach_msg_header_t header; unsigned char bytes[4096]; } message;
        kern_return_t kr = mach_msg(&message.header, MACH_RCV_MSG, 0, sizeof(message),
                                    PortSet, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
        if (kr != KERN_SUCCESS) {
            if (kr == MACH_RCV_INTERRUPTED || kr == MACH_RCV_TOO_LARGE) continue;
            /* Publish failure without racing the immutable published port names.
             * Retire every scene/capability, not just the registration endpoint. */
            ReceiverFailed.store(true, std::memory_order_release);
            mach_port_destroy(mach_task_self(), PublicPort);
            NSAutoreleasePool *pool = [NSAutoreleasePool new];
            while (!Contexts.empty()) destroyContext(Contexts.begin()->second);
            mach_port_destroy(mach_task_self(), PortSet);
            [pool drain];
            return NULL;
        }
        NSAutoreleasePool *pool = [NSAutoreleasePool new];
        @try { handleMessage(&message.header); }
        @catch (id exception) {
            if (hasReply(&message.header)) sendResponse(&message.header, KERN_FAILURE);
        }
        mach_msg_destroy(&message.header);
        [pool drain];
    }
}

void initializeServer() {
    mach_port_t port = MACH_PORT_NULL, set = MACH_PORT_NULL;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port) != KERN_SUCCESS) return;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_PORT_SET, &set) != KERN_SUCCESS ||
        mach_port_move_member(mach_task_self(), port, set) != KERN_SUCCESS ||
        mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND) != KERN_SUCCESS) {
        if (MACH_PORT_VALID(set)) mach_port_destroy(mach_task_self(), set);
        mach_port_destroy(mach_task_self(), port);
        return;
    }
    PublicPort = port;
    PortSet = set;
    pthread_t thread;
    if (pthread_create(&thread, NULL, receiveMessages, NULL) != 0) {
        PublicPort = MACH_PORT_NULL;
        PortSet = MACH_PORT_NULL;
        mach_port_destroy(mach_task_self(), port);
        mach_port_destroy(mach_task_self(), set);
        return;
    }
    pthread_detach(thread);
}

kern_return_t exchange(mach_msg_header_t *request, mach_msg_size_t size,
                       void *response, mach_msg_size_t capacity) {
    if (getpid() != OriginalProcess) return KERN_FAILURE;
    mach_port_t replyPort = MACH_PORT_NULL;
    kern_return_t kr = mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &replyPort);
    if (kr != KERN_SUCCESS) return kr;
    request->msgh_bits |= MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE);
    request->msgh_local_port = replyPort;
    request->msgh_size = size;
    kr = mach_msg(request, MACH_SEND_MSG | MACH_SEND_TIMEOUT, size, 0,
                  MACH_PORT_NULL, Timeout, MACH_PORT_NULL);
    /* A post-copyin send failure pseudo-receives the copied rights and OOL
     * mappings. Its destination disposition is now PORT_SEND, not COPY_SEND;
     * destroy that returned ownership, never the caller's original capability
     * or the original NSData bytes on a pre-copyin failure. */
    if (kr != KERN_SUCCESS &&
        MACH_MSGH_BITS_REMOTE(request->msgh_bits) == MACH_MSG_TYPE_PORT_SEND) {
        /* Pseudo-copyout does not reverse header ports. mach_msg_destroy
         * treats local_port as a receive destination, so release this returned
         * reply send-once right explicitly. */
        if (MACH_MSGH_BITS_LOCAL(request->msgh_bits) == MACH_MSG_TYPE_PORT_SEND_ONCE &&
            MACH_PORT_VALID(request->msgh_local_port))
            mach_port_deallocate(mach_task_self(), request->msgh_local_port);
        request->msgh_local_port = MACH_PORT_NULL;
        mach_msg_destroy(request);
    }
    if (kr == KERN_SUCCESS)
        kr = mach_msg((mach_msg_header_t *)response, MACH_RCV_MSG | MACH_RCV_TIMEOUT,
                      0, capacity, replyPort, Timeout, MACH_PORT_NULL);
    mach_port_destroy(mach_task_self(), replyPort);
    return kr;
}

kern_return_t simpleExchange(mach_port_t context, mach_msg_id_t operation, NSData *data) {
    SceneRequest request = {};
    request.header.msgh_remote_port = context;
    request.header.msgh_id = operation;
    mach_msg_size_t size = sizeof(Request);
    if (data) {
        if (![data length] || [data length] > MaxScene) return KERN_INVALID_ARGUMENT;
        request.header.msgh_bits = MACH_MSGH_BITS_COMPLEX;
        request.body.msgh_descriptor_count = 1;
        request.data.address = (void *)[data bytes];
        request.data.size = (mach_msg_size_t)[data length];
        request.data.copy = MACH_MSG_VIRTUAL_COPY;
        request.data.deallocate = FALSE;
        request.data.type = MACH_MSG_OOL_DESCRIPTOR;
        size = sizeof(request);
    }
    struct { Response response; mach_msg_max_trailer_t trailer; } buffer = {};
    kern_return_t kr = exchange(&request.header, size, &buffer, sizeof(buffer));
    if (kr != KERN_SUCCESS) return kr;
    Response *response = &buffer.response;
    bool valid = response->header.msgh_id == Reply && response->header.msgh_size == sizeof(Response) &&
        !(response->header.msgh_bits & MACH_MSGH_BITS_COMPLEX) &&
        !MACH_PORT_VALID(response->header.msgh_remote_port);
    kr = valid ? response->result : KERN_INVALID_ARGUMENT;
    mach_msg_destroy(&response->header);
    return kr;
}
}

mach_port_t CARemoteServerPort(void) {
    if (getpid() != OriginalProcess) return MACH_PORT_NULL;
    pthread_once(&Once, initializeServer);
    return ReceiverFailed.load(std::memory_order_acquire) ? MACH_PORT_NULL : PublicPort;
}

kern_return_t CARemoteContextCreate(mach_port_t server, uint32_t *identifier, mach_port_t *context) {
    if (!identifier || !context || !MACH_PORT_VALID(server)) return KERN_INVALID_ARGUMENT;
    *identifier = 0;
    *context = MACH_PORT_NULL;
    Request request = {};
    request.header.msgh_remote_port = server;
    request.header.msgh_id = Register;
    struct { RegistrationResponse response; mach_msg_max_trailer_t trailer; } buffer = {};
    kern_return_t kr = exchange(&request.header, sizeof(request), &buffer, sizeof(buffer));
    if (kr != KERN_SUCCESS) return kr;
    RegistrationResponse *response = &buffer.response;
    bool valid = response->header.msgh_id == Reply && response->header.msgh_size == sizeof(*response) &&
        (response->header.msgh_bits & MACH_MSGH_BITS_COMPLEX) &&
        !MACH_PORT_VALID(response->header.msgh_remote_port) &&
        response->body.msgh_descriptor_count == 1 &&
        response->capability.type == MACH_MSG_PORT_DESCRIPTOR &&
        response->capability.disposition == MACH_MSG_TYPE_PORT_SEND;
    if (!valid) kr = KERN_INVALID_ARGUMENT;
    else if (response->result != KERN_SUCCESS) kr = response->result;
    else if (!response->identifier || !MACH_PORT_VALID(response->capability.name)) kr = KERN_INVALID_ARGUMENT;
    else {
        *identifier = response->identifier;
        *context = response->capability.name;
        response->capability.name = MACH_PORT_NULL;
    }
    mach_msg_destroy(&response->header);
    return kr;
}

kern_return_t CARemoteContextPublish(mach_port_t context, NSData *data) {
    if (!MACH_PORT_VALID(context) || !data) return KERN_INVALID_ARGUMENT;
    return simpleExchange(context, Publish, data);
}

void CARemoteContextInvalidate(mach_port_t context) {
    if (!MACH_PORT_VALID(context)) return;
    if (getpid() == OriginalProcess) simpleExchange(context, Invalidate, nil);
    mach_port_deallocate(mach_task_self(), context);
}

CALayer *CARemoteCopyLayer(uint32_t identifier) {
    if (getpid() != OriginalProcess) return nil;
    pthread_once(&Once, initializeServer);
    pthread_mutex_lock(&Lock);
    auto found = Identifiers.find(identifier);
    CALayer *layer = found == Identifiers.end() ? nil : [found->second->layer retain];
    pthread_mutex_unlock(&Lock);
    return layer;
}
