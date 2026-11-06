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

#import <QuartzCore/CALayerHost.h>
#import <QuartzCore/CALayerContext.h>
#import "CALayerInternal.h"
#import "CARemoteLayerInternal.h"

@implementation CALayerHost

- (uint32_t)contextId { return _contextId; }

- (void)setContextId:(uint32_t)identifier {
    CARemoteTransactionLock();
    @try {
        _contextId = identifier;
        [self _remoteLayerChanged];
        if (_contextId)
            [_context startTimerIfNeeded];
    } @finally {
        CARemoteTransactionUnlock();
    }
}

- (void)_setContext:(CALayerContext *)context {
    [super _setContext:context];
    if (_contextId)
        [context startTimerIfNeeded];
}

- (CALayer *)_copyHostedLayer {
    return CARemoteCopyLayer(_contextId);
}

@end
