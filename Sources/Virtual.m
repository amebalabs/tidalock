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

// WindowServer may defer removing a display until after wake. Trying to
// register its identity again during that interval fails.
static const unsigned int vendor = 0xF0AD, product = 5120, serial = 5710;
static BOOL identityInUse(void) {
  CGDirectDisplayID ids[32];
  uint32_t count = 0;
  if (CGGetOnlineDisplayList(32, ids, &count) != kCGErrorSuccess)
    return YES;
  for (uint32_t i = 0; i < count; i++) {
    if (CGDisplayVendorNumber(ids[i]) == vendor &&
        CGDisplayModelNumber(ids[i]) == product &&
        CGDisplaySerialNumber(ids[i]) == serial)
      return YES;
  }
  return NO;
}

static BOOL configure(unsigned int rate, const uint32_t *widths, size_t count) {
  CGVirtualDisplaySettings *settings =
      [NSClassFromString(@"CGVirtualDisplaySettings") new];
  settings.hiDPI = 1;
  NSMutableArray *modes = [NSMutableArray arrayWithCapacity:count];
  for (size_t i = 0; i < count; i++) {
    CGVirtualDisplayMode *mode = [[NSClassFromString(@"CGVirtualDisplayMode")
        alloc] initWithWidth:widths[i]
                      height:widths[i] * 9 / 16
                 refreshRate:rate];
    if (!mode)
      return NO;
    [modes addObject:mode];
  }
  settings.modes = modes;
  return [display applySettings:settings];
}

CGDirectDisplayID makeVirtualDisplay(unsigned int refreshRate,
                                     const uint32_t *widths, size_t count) {
  if (!widths || !count)
    return 0;
  // Sleep can make an online display inactive. Keep its desktop and windows.
  if (display && CGDisplayIsOnline(display.displayID)) {
    if (requestedRate != refreshRate && CGDisplayIsActive(display.displayID) &&
        configure(refreshRate, widths, count))
      requestedRate = refreshRate;
    return display.displayID;
  }
  display = nil;
  if (identityInUse() || !NSClassFromString(@"CGVirtualDisplayMode") ||
      !NSClassFromString(@"CGVirtualDisplaySettings"))
    return 0;
  CGVirtualDisplayDescriptor *d =
      [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
  d.name = @"Tidalock 5K";
  d.queue = dispatch_get_main_queue();
  d.vendorID = vendor;
  d.productID = product;
  d.serialNum = serial;
  unsigned int largest = widths[0];
  for (size_t i = 1; i < count; i++)
    largest = MAX(largest, widths[i]);
  d.maxPixelsWide = largest * 2;
  d.maxPixelsHigh = largest * 2 * 9 / 16;
  d.sizeInMillimeters = CGSizeMake(596.7, 335.7);
  d.redPrimary = CGPointMake(.68, .32);
  d.greenPrimary = CGPointMake(.265, .69);
  d.bluePrimary = CGPointMake(.15, .06);
  d.whitePoint = CGPointMake(.3127, .329);
  display =
      [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:d];
  if (!display && count > 1 && !identityInUse()) {
    // Some configurations support 5K but reject a larger backing surface.
    d.maxPixelsWide = widths[0] * 2;
    d.maxPixelsHigh = widths[0] * 2 * 9 / 16;
    count = 1;
    display =
        [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:d];
  }
  if (!display)
    return 0;
  requestedRate = refreshRate;
  if (configure(refreshRate, widths, count) ||
      (refreshRate != 60 && configure(60, widths, count)) ||
      configure(60, widths, 1))
    return display.displayID;
  display = nil;
  return 0;
}
