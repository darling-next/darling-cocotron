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

#import <Foundation/Foundation.h>
#include <mach/mach.h>
#include <sys/types.h>
#include <stdint.h>

@class CALayer;

@interface CAContext : NSObject {
@package
    mach_port_t _remotePort;
    uint32_t _contextId;
    pid_t _ownerPID;
    CALayer *_layer;
    CAContext *_nextContext;
    BOOL _valid;
    BOOL _dirty;
}
+ (CAContext *)remoteContextWithOptions:(NSDictionary *)options;
@property(readonly) uint32_t contextId;
@property(retain) CALayer *layer;
@property(readonly, getter=isValid) BOOL valid;
- (void)invalidate;
- (void)_markDirty;
@end
