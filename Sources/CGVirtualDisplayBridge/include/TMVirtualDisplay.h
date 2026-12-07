#pragma once
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// Small public wrapper around the private CoreGraphics CGVirtualDisplay classes.
/// The private classes are resolved at runtime, so nothing links against their symbols.
@interface TMVirtualDisplay : NSObject
@property (nonatomic, readonly) CGDirectDisplayID displayID;
@property (nonatomic, readonly) uint32_t width;
@property (nonatomic, readonly) uint32_t height;

+ (BOOL)isAvailable;
- (nullable instancetype)initWithName:(NSString *)name
                                width:(uint32_t)width
                               height:(uint32_t)height
                          refreshRate:(double)refreshRate
                               serial:(uint32_t)serial;
/// Switches the display to a new mode. Returns NO if CoreGraphics refused it.
- (BOOL)setWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)refreshRate;
@end

NS_ASSUME_NONNULL_END
