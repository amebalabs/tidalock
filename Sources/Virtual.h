#include "AudioRing.h"
#include "Tiles.h"
#import <CoreGraphics/CoreGraphics.h>

// Logical widths of 16:9 Retina modes, default first.
CGDirectDisplayID makeVirtualDisplay(unsigned int refreshRate,
                                     const uint32_t *widths, size_t count);
void releaseDisplay(void);
