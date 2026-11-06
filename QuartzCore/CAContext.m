/*
 This file is part of Darling.

 Copyright (C) 2025 Darling Developers

 Darling is free software: you can redistribute it and/or modify
 it under the terms of the GNU General Public License as published by
 the Free Software Foundation, either version 3 of the License, or
 (at your option) any later version.

 Darling is distributed in the hope that it will be useful,
 but WITHOUT ANY WARRANTY; without even the implied warranty of
 MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 GNU General Public License for more details.

 You should have received a copy of the GNU General Public License
 along with Darling.  If not, see <http://www.gnu.org/licenses/>.
*/

#import <QuartzCore/CAContext.h>
#import <QuartzCore/CATransaction.h>
#import "CARemoteLayerInternal.h"
#include <pthread.h>
#include <unistd.h>

static pthread_once_t transactionOnce = PTHREAD_ONCE_INIT;
static pthread_mutex_t transactionMutex;
static CAContext *contexts;

static void transactionBeforeFork(void) { pthread_mutex_lock(&transactionMutex); }
static void transactionAfterFork(void) { pthread_mutex_unlock(&transactionMutex); }
static void transactionChildFork(void) {
    contexts = nil;
    pthread_mutex_unlock(&transactionMutex);
}

static void initializeTransactionMutex(void) {
    pthread_mutexattr_t attributes;
    pthread_mutexattr_init(&attributes);
    pthread_mutexattr_settype(&attributes, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&transactionMutex, &attributes);
    pthread_mutexattr_destroy(&attributes);
    pthread_atfork(transactionBeforeFork, transactionAfterFork, transactionChildFork);
}

void CARemoteTransactionLock(void) {
    pthread_once(&transactionOnce, initializeTransactionMutex);
    pthread_mutex_lock(&transactionMutex);
}

void CARemoteTransactionUnlock(void) {
    pthread_mutex_unlock(&transactionMutex);
}

@interface CAContext (Commit)
- (void)_commit;
@end

void CARemoteCommitContexts(void) {
    CARemoteTransactionLock();
    NSMutableArray *dirty = nil;
    @try {
        for (CAContext *context = contexts; context; context = context->_nextContext) {
            if (context->_dirty && context->_ownerPID == getpid()) {
                if (!dirty)
                    dirty = [[NSMutableArray alloc] init];
                [dirty addObject:context];
            }
        }
        for (CAContext *context in dirty)
            [context _commit];
    } @finally {
        [dirty release];
        CARemoteTransactionUnlock();
    }
}

@implementation CAContext

+ (CAContext *)remoteContextWithOptions:(NSDictionary *)options {
    id portValue = [options objectForKey:@"port_number"];
    if (portValue && (![portValue isKindOfClass:[NSNumber class]] ||
                     [portValue unsignedLongLongValue] > UINT32_MAX))
        [NSException raise:NSInvalidArgumentException format:@"Invalid remote context port"];
    mach_port_t server = portValue ? [portValue unsignedIntValue] : CARemoteServerPort();
    CAContext *context = [[self alloc] init];
    if (!context)
        return nil;
    kern_return_t result = CARemoteContextCreate(server, &context->_contextId,
                                                &context->_remotePort);
    if (result != KERN_SUCCESS) {
        [context release];
        return nil;
    }
    context->_ownerPID = getpid();
    context->_valid = YES;
    CARemoteTransactionLock();
    context->_nextContext = contexts;
    contexts = context;
    CARemoteTransactionUnlock();
    return [context autorelease];
}

- (uint32_t)contextId { return _contextId; }

- (BOOL)isValid {
    CARemoteTransactionLock();
    BOOL valid = _valid && _ownerPID == getpid();
    CARemoteTransactionUnlock();
    return valid;
}

- (CALayer *)layer {
    CARemoteTransactionLock();
    CALayer *layer = [[_layer retain] autorelease];
    CARemoteTransactionUnlock();
    return layer;
}

- (void)setLayer:(CALayer *)layer {
    CARemoteTransactionLock();
    @try {
        if (!_valid || _ownerPID != getpid())
            [NSException raise:NSInternalInconsistencyException
                        format:@"Cannot assign a layer to an invalid remote context"];
        if (layer == _layer)
            return;
        if (layer && ![layer isKindOfClass:[CALayer class]])
            [NSException raise:NSInvalidArgumentException format:@"Expected a CALayer"];
        id owner = [layer _remoteContext];
        if (owner && owner != self)
            [NSException raise:NSInvalidArgumentException
                        format:@"Layer already belongs to a remote context"];
        // Retain before detaching: the old tree may be its only owner.
        [layer retain];
        [layer removeFromSuperlayer];
        [_layer _setRemoteContext:nil];
        [_layer release];
        _layer = layer;
        [layer _setRemoteContext:self];
        [self _markDirty];
    } @finally {
        CARemoteTransactionUnlock();
    }
}

- (void)_markDirty {
    CARemoteTransactionLock();
    @try {
        if (_valid && !_dirty && _ownerPID == getpid()) {
            _dirty = YES;
            /* Reuse the existing implicit transaction's run-loop commit. */
            [CATransaction valueForKey:kCATransactionDisableActions];
        }
    } @finally {
        CARemoteTransactionUnlock();
    }
}

- (void)_commit {
    if (!_valid || !_dirty || _ownerPID != getpid())
        return;
    NSString *error = nil;
    NSData *scene = CARemoteSceneCreateData(_layer, &error);
    if (!scene)
        [NSException raise:NSInvalidArgumentException
                    format:@"Cannot encode remote layer: %@", error];
    kern_return_t result;
    @try {
        result = CARemoteContextPublish(_remotePort, scene);
    } @finally {
        [scene release];
    }
    if (result != KERN_SUCCESS)
        [NSException raise:NSInternalInconsistencyException
                    format:@"Remote layer publication failed: %d", result];
    _dirty = NO;
}

- (void)invalidate {
    CARemoteTransactionLock();
    @try {
        if (!_valid)
            return;
        CAContext **link = &contexts;
        while (*link && *link != self)
            link = &(*link)->_nextContext;
        if (*link)
            *link = _nextContext;
        _nextContext = nil;
        _valid = NO;
        _dirty = NO;
        [_layer _setRemoteContext:nil];
        [_layer release];
        _layer = nil;
        if (_ownerPID == getpid())
            CARemoteContextInvalidate(_remotePort);
        _remotePort = MACH_PORT_NULL;
    } @finally {
        CARemoteTransactionUnlock();
    }
}

- (void)dealloc {
    [self invalidate];
    [super dealloc];
}

@end
