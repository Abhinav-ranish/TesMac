#import "TMVirtualDisplay.h"
#import <dispatch/dispatch.h>

// Declarations matching CoreGraphics' private classes (macOS 14/15). Only used for message
// sends; the classes themselves are looked up with NSClassFromString.
@interface CGVirtualDisplayMode : NSObject
@property (nonatomic, readonly) uint32_t width;
@property (nonatomic, readonly) uint32_t height;
@property (nonatomic, readonly) double refreshRate;
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic, strong) NSArray *modes;
@property (nonatomic) uint32_t hiDPI;
@end

@interface CGVirtualDisplayDescriptor : NSObject
@property (nonatomic, strong) NSString *name;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic) uint32_t vendorID;
@property (nonatomic) uint32_t productID;
@property (nonatomic) uint32_t serialNum;
@property (nonatomic) uint32_t maxPixelsWide;
@property (nonatomic) uint32_t maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic, copy, nullable) id terminationHandler;
@end

@interface CGVirtualDisplay : NSObject
@property (nonatomic, readonly) CGDirectDisplayID displayID;
- (nullable instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
@end

@implementation TMVirtualDisplay {
    id _display;  // CGVirtualDisplay; must stay retained or the display disappears
}

+ (BOOL)isAvailable {
    return NSClassFromString(@"CGVirtualDisplay") != nil &&
           NSClassFromString(@"CGVirtualDisplayDescriptor") != nil &&
           NSClassFromString(@"CGVirtualDisplaySettings") != nil &&
           NSClassFromString(@"CGVirtualDisplayMode") != nil;
}

- (nullable instancetype)initWithName:(NSString *)name
                                width:(uint32_t)width
                               height:(uint32_t)height
                          refreshRate:(double)refreshRate
                               serial:(uint32_t)serial {
    if (!(self = [super init])) return nil;
    if (![TMVirtualDisplay isAvailable]) return nil;

    CGVirtualDisplayDescriptor *desc = [[NSClassFromString(@"CGVirtualDisplayDescriptor") alloc] init];
    desc.name = name;
    desc.queue = dispatch_queue_create("tesmac.virtualdisplay", DISPATCH_QUEUE_SERIAL);
    desc.vendorID = 0x7E5A;
    desc.productID = 0x0001;
    desc.serialNum = serial;
    SEL serialNumber = NSSelectorFromString(@"setSerialNumber:");
    if ([desc respondsToSelector:serialNumber]) {
        [(id)desc setValue:@(serial) forKey:@"serialNumber"];
    }
    desc.maxPixelsWide = 3840;
    desc.maxPixelsHigh = 2400;
    desc.sizeInMillimeters = CGSizeMake(330, 206);  // ~15.4 inch, like the car's screen
    desc.terminationHandler = ^(id a, id b) { NSLog(@"TesMac: virtual display terminated"); };

    _display = [(CGVirtualDisplay *)[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:desc];
    if (!_display) return nil;
    if (![self setWidth:width height:height refreshRate:refreshRate]) return nil;
    return self;
}

- (BOOL)setWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)refreshRate {
    CGVirtualDisplayMode *mode = [(CGVirtualDisplayMode *)[NSClassFromString(@"CGVirtualDisplayMode") alloc]
        initWithWidth:width height:height refreshRate:refreshRate];
    CGVirtualDisplaySettings *settings = [[NSClassFromString(@"CGVirtualDisplaySettings") alloc] init];
    if (mode == nil || settings == nil) return NO;
    settings.modes = @[ mode ];
    settings.hiDPI = 0;
    BOOL ok = [(CGVirtualDisplay *)_display applySettings:settings];
    if (ok) {
        _width = width;
        _height = height;
    }
    return ok;
}

- (CGDirectDisplayID)displayID {
    return [(CGVirtualDisplay *)_display displayID];
}

@end
