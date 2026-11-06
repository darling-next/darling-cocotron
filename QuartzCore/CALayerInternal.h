/*
 * This file is part of Darling.
 *
 * Copyright (C) 2022 Darling developers
 *
 * Darling is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * Darling is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with Darling.  If not, see <http://www.gnu.org/licenses/>.
 */

#import <QuartzCore/CALayer.h>

@interface CALayer (Internal)
- (void) _setContext: (CALayerContext *) context;
- (NSNumber *) _textureId;
- (void) _setTextureId: (NSNumber *) value;
@end

#ifdef __cplusplus
extern "C" {
#endif
__attribute__((visibility("hidden")))
void CAStartAnimationsInLayer(CALayer *layer, CFTimeInterval time);
__attribute__((visibility("hidden")))
CGFloat CAInterpolateFloatInLayerKey(CALayer *layer, NSString *key, CFTimeInterval time);
__attribute__((visibility("hidden")))
CGPoint CAInterpolatePointInLayerKey(CALayer *layer, NSString *key, CFTimeInterval time);
__attribute__((visibility("hidden")))
CGRect CAInterpolateRectInLayerKey(CALayer *layer, NSString *key, CFTimeInterval time);
#ifdef __cplusplus
}
#endif
