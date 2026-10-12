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

#import <QuartzCore/CADisplay.h>

/* A DOCUMENTED METHOD-FREE CLASS. Read this before adding anything to it.
 *
 * MEASURED NEED, 2026-10-12, while walking Xcode 26.3's load-time dependency ladder in a guest.
 * DVTInstrumentsFoundation binds _OBJC_CLASS_$_CADisplay eagerly through __DATA __objc_classrefs, and
 * the class existed nowhere in this component. Because the classref is eager, the image fails at load
 * without it, which is why this class and not merely the framework declaration is the fix.
 *
 * WHY IT IS METHOD-FREE BY DECISION, not by omission: the client binds the classref and sends it
 * NOTHING. Zero selectors reference CADisplay anywhere in the image -- objc metadata and disassembly
 * both return nothing -- so this is the ordinary shape for this client, and by the same measure it
 * binds 223 classrefs in total. Guessing display semantics here (a mainDisplay, a bounds, a refresh
 * rate) would look like it knows what a display is and be wrong in a way nobody could see, which is
 * the same mistake as guessing an AA* signature, one class wide.
 *
 * Left method-free and standalone -- deliberately NOT a subclass of anything, because deriving it from
 * an existing class would itself be a guess about what a display is -- any future caller gets ordinary
 * Objective-C defaults rather than a plausible wrong answer.
 *
 * IF A FUTURE CALLER NEEDS BEHAVIOUR, THIS FILE IS WHERE IT GOES. Implement it for real then, with the
 * measurement of what that caller demands.
 */
@implementation CADisplay

@end
