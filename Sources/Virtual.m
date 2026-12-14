#import "Virtual.h"
#import <AppKit/AppKit.h>
// macOS private CGVirtualDisplay API, availability can change.
@interface CGVirtualDisplayDescriptor : NSObject
@property unsigned int maxPixelsWide, maxPixelsHigh, vendorID, productID,
    serialNum;
@property(copy) NSString *name;
@property CGSize sizeInMillimeters;
@property CGPoint redPrimary, greenPrimary, bluePrimary, whitePoint;
@property(strong) dispatch_queue_t queue;
@end
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned)width
                       height:(unsigned)height
                  refreshRate:(double)hz;
@end
@interface CGVirtualDisplaySettings : NSObject
@property unsigned int hiDPI;
@property(copy) NSArray *modes;
@end
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property(readonly) CGDirectDisplayID displayID;
@end
static CGVirtualDisplay *display;
static unsigned int requestedRate;
void releaseDisplay(void) { display = nil; }
CGDirectDisplayID makeDisplay(unsigned int refreshRate) {
  // Keep the desktop (and its windows) on a short authenticated reconnect.
  if (display && requestedRate == refreshRate &&
      CGDisplayIsActive(display.displayID))
    return display.displayID;
  display = nil;
  requestedRate = refreshRate;
  if (!NSClassFromString(@"CGVirtualDisplayMode") ||
      !NSClassFromString(@"CGVirtualDisplaySettings"))
    return 0;
  CGVirtualDisplayDescriptor *d =
      [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
  d.name = @"Tidalock 5K";
  d.queue = dispatch_get_main_queue();
  d.vendorID = 0xF0AD;
  d.productID = 5120;
  d.serialNum = 5710;
  d.maxPixelsWide = 5120;
  d.maxPixelsHigh = 2880;
  d.sizeInMillimeters = CGSizeMake(596.7, 335.7);
  d.redPrimary = CGPointMake(.68, .32);
  d.greenPrimary = CGPointMake(.265, .69);
  d.bluePrimary = CGPointMake(.15, .06);
  d.whitePoint = CGPointMake(.3127, .329);
  display =
      [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:d];
  CGVirtualDisplaySettings *settings =
      [NSClassFromString(@"CGVirtualDisplaySettings") new];
  settings.hiDPI = 1;
  settings.modes = @[ [[NSClassFromString(@"CGVirtualDisplayMode") alloc]
      initWithWidth:2560
             height:1440
        refreshRate:refreshRate] ];
  if ([display applySettings:settings])
    return display.displayID;
  if (refreshRate != 60) {
    settings.modes = @[ [[NSClassFromString(@"CGVirtualDisplayMode") alloc]
        initWithWidth:2560
               height:1440
          refreshRate:60.0] ];
    if ([display applySettings:settings])
      return display.displayID;
  }
  display = nil;
  return 0;
}
