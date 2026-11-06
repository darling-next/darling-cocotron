/*
 This file is part of Darling.

 Copyright (C) 2026 Darling contributors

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

/* Process-local renderer options and completed render calls. The source-built
 * remote server uses the same local rendering paths, not a native CA server. */
#include <stdatomic.h>
#include <stdint.h>
#import "CARemoteLayerInternal.h"

#define CARENDER_SERVER_DEBUG_OPTION_COUNT 64

static int debugOptions[CARENDER_SERVER_DEBUG_OPTION_COUNT];
static _Atomic uint32_t frameCounter;

void CARenderServerRecordFrame(void) {
    atomic_fetch_add_explicit(&frameCounter, 1, memory_order_relaxed);
}

int CARenderServerGetDebugOption(unsigned int server, unsigned int option)
{
	if (option < CARENDER_SERVER_DEBUG_OPTION_COUNT)
        return debugOptions[option];
	return 0;
}

void CARenderServerSetDebugOption(unsigned int server, unsigned int option, int value)
{
	if (option < CARENDER_SERVER_DEBUG_OPTION_COUNT)
        debugOptions[option] = value;
}

int CARenderServerGetFrameCounter(unsigned int server)
{
    return (int)atomic_load_explicit(&frameCounter, memory_order_relaxed);
}
