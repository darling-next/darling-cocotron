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

/* TRUE-ANSWER implementations, the same shape as libRosetta's and Metal's. These are NOT stubs and
 * must not print a "STUB:" line: they report facts about a guest that has no render server, and a
 * reader must be able to tell a fact-answer from a placeholder by the text alone.
 *
 * MEASURED NEED, 2026-10-12, while walking Xcode 26.3's load-time dependency ladder in a guest.
 * DVTInstrumentsFoundation links /System/Library/Frameworks/QuartzCore.framework/Versions/A/QuartzCore
 * and binds four symbols from it eagerly: these three functions through __DATA_CONST __got, each
 * called twice, and the classref _OBJC_CLASS_$_CADisplay. None of the four existed anywhere in this
 * component. The framework's declared compatibility version (1.2.0) already MATCHES the client's
 * demand -- that is the value dyld compares, so no version claim was needed -- while its current
 * version (1.11.0) is below the demanded 1193.38.0 and is deliberately left alone, since dyld does not
 * enforce the current version (the CoreData proof, same decision as the four version reverts).
 *
 * WHY THE ANSWERS ARE FACTS. CARenderServerGetFrameCounter's two call sites both pass zero as the
 * argument and store the RESULT into the client's own ivar DTGraphicsService._lastFPSCount. Nothing
 * tests it, nothing branches on it: the number is recorded. So "zero frames have been rendered" is the
 * truthful answer in a guest with no render server, not a value chosen to steer a caller.
 *
 * THE DEBUG OPTION REGISTER IS HONOURED, not dropped. A set-then-get sequence returns what was set,
 * because that is the ordinary meaning of an option register and it is strictly more honest than
 * ignoring the caller. What does not exist is the server behind it, which is why an option that has
 * never been set reads as zero. The two debug-option call sites show the shape this serves, and they
 * also show that zero is the RIGHT initial value rather than merely a convenient one: one gets option
 * 10 and INVERTS it (xorb $0x1, %al) before storing it into DTGraphicsService._capFPS, so an unset
 * option makes the client record capFPS as true -- a coherent default for it to hold. The other passes
 * a variable index and forwards the result as a boolean, and on the write path one site passes 0 while
 * another passes setne of a test, so the client writes and reads booleans. That is a register with real
 * state, which is why dropping the value would have been a silent lie.
 */

#define CARENDER_SERVER_DEBUG_OPTION_COUNT 64

static int debugOptions[CARENDER_SERVER_DEBUG_OPTION_COUNT];

int CARenderServerGetDebugOption(unsigned int server, unsigned int option)
{
	/* The register's value, which is zero until something sets it -- this guest has no render
	 * server to hold state on the caller's behalf, so the register is all there is. */
	if (option < CARENDER_SERVER_DEBUG_OPTION_COUNT)
		return debugOptions[option];
	return 0;
}

void CARenderServerSetDebugOption(unsigned int server, unsigned int option, int value)
{
	/* Honoured rather than dropped, so set-then-get behaves as a caller expects. */
	if (option < CARENDER_SERVER_DEBUG_OPTION_COUNT)
		debugOptions[option] = value;
}

int CARenderServerGetFrameCounter(unsigned int server)
{
	/* No render server exists in this guest, so no frame has been rendered: zero is the fact. */
	return 0;
}
