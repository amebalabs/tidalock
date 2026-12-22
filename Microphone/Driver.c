// One public microphone and a hidden, output-only feed. Both use the same
// clock and fixed mono format. No files, sockets or app code in coreaudiod.
#include <CoreAudio/AudioServerPlugIn.h>
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <string.h>

typedef AudioServerPlugInDriverRef Driver;
typedef AudioObjectID ID;
typedef const AudioObjectPropertyAddress *Address;
typedef const AudioServerPlugInIOCycleInfo *Cycle;
enum { Plugin = kAudioObjectPlugInObject, Mic, Feed, InputStream, OutputStream };
enum { Rate = 48000, Period = 16384 };
#define Bundle "com.melonamin.tidalock.microphone"
static const AudioStreamBasicDescription format = {
  Rate, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked, 4, 1, 4, 1, 32, 0
};
static _Atomic UInt32 clients[2];
static UInt64 epoch;
static double ticksPerFrame;

static OSStatus initialize(Driver driver, AudioServerPlugInHostRef host) {
  mach_timebase_info_data_t timebase;
  mach_timebase_info(&timebase);
  ticksPerFrame = 1e9 * timebase.denom / timebase.numer / Rate;
  epoch = mach_absolute_time();
  return noErr;
}

static OSStatus timestamp(Driver driver, ID device, UInt32 client, Float64 *sample,
                          UInt64 *host, UInt64 *seed) {
  UInt64 periods = (mach_absolute_time() - epoch) / (ticksPerFrame * Period);
  *sample = periods * Period;
  *host = epoch + (UInt64)(*sample * ticksPerFrame);
  *seed = 1;
  return noErr;
}

static OSStatus start(Driver driver, ID device, UInt32 client) {
  if (device != Mic && device != Feed) return kAudioHardwareBadObjectError;
  clients[device - Mic]++;
  return noErr;
}

static OSStatus stop(Driver driver, ID device, UInt32 client) {
  if (device != Mic && device != Feed) return kAudioHardwareBadObjectError;
  clients[device - Mic]--;
  return noErr;
}

static Boolean supports(ID device, UInt32 operation) {
  return (device == Mic && operation == kAudioServerPlugInIOOperationReadInput) ||
         (device == Feed && operation == kAudioServerPlugInIOOperationWriteMix);
}

static OSStatus willDo(Driver driver, ID device, UInt32 client, UInt32 operation,
                       Boolean *will, Boolean *inPlace) {
  *will = supports(device, operation);
  *inPlace = true;
  return noErr;
}

static OSStatus boundary(Driver driver, ID device, UInt32 client, UInt32 operation,
                         UInt32 frames, Cycle cycle) { return noErr; }

// HAL renders output ahead of the clock and reads input behind it. Tag each
// sample with its ring revolution so late readers and gaps get silence. A
// single atomic word keeps tag and Float32 together on the two I/O threads.
static _Atomic UInt64 ring[Period];
static OSStatus process(Driver driver, ID device, ID stream, UInt32 client, UInt32 operation,
                        UInt32 frames, Cycle cycle, void *buffer, void *secondary) {
  if (!buffer || !supports(device, operation)) return kAudioHardwareIllegalOperationError;
  UInt64 frame = (SInt64)(device == Mic ? cycle->mInputTime : cycle->mOutputTime).mSampleTime;
  float *samples = buffer;
  for (UInt32 i = 0; i < frames; ++i, ++frame) {
    _Atomic UInt64 *slot = &ring[frame % Period];
    UInt32 tag = (UInt32)(frame / Period) + 1;
    UInt32 bits;
    if (device == Feed) {
      memcpy(&bits, samples + i, sizeof(bits));
      atomic_store_explicit(slot, ((UInt64)tag << 32) | bits, memory_order_relaxed);
    } else {
      UInt64 word = atomic_load_explicit(slot, memory_order_relaxed);
      bits = (word >> 32) == tag ? (UInt32)word : 0;
      memcpy(samples + i, &bits, sizeof(bits));
    }
  }
  return noErr;
}

// Use one description for HasProperty, size queries and reads. All values
// are immutable except the running state. CFSTR values have static lifetime.
static OSStatus property(ID id, Address address, UInt32 qualifierSize, const void *qualifier,
                         UInt32 capacity, UInt32 *size, void *data) {
  if (id < Plugin || id > OutputStream) return kAudioHardwareBadObjectError;
  const ID devices[] = { Mic, Feed };
  const ID classes[] = { 0, kAudioPlugInClassID, kAudioDeviceClassID, kAudioDeviceClassID,
                         kAudioStreamClassID, kAudioStreamClassID };
  const ID owners[] = { 0, kAudioObjectUnknown, Plugin, Plugin, Mic, Feed };
  const Boolean input = id == Mic || id == InputStream;
  const Boolean matches = address->mScope == kAudioObjectPropertyScopeGlobal ||
    address->mScope == (input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput);
  const UInt32 key = address->mSelector;
  const AudioValueRange rate = {Rate, Rate};
  const AudioStreamRangedDescription ranged = {format, rate};
  CFStringRef uid = input ? CFSTR(Bundle ".input") : CFSTR(Bundle ".feed");
  UInt32 number = 0;
  CFStringRef string = NULL;
  const void *value = &number;
  *size = sizeof(number);

  switch (key) {
    case kAudioObjectPropertyBaseClass: number = kAudioObjectClassID; break;
    case kAudioObjectPropertyClass: number = classes[id]; break;
    case kAudioObjectPropertyOwner: number = owners[id]; break;
    case kAudioObjectPropertyManufacturer: string = CFSTR("Tidalock"); break;
    case kAudioObjectPropertyName:
      string = input || id == Plugin ? CFSTR("Tidalock Microphone") : CFSTR("Tidalock Feed");
      break;
    default:
      if (id == Plugin) {
        switch (key) {
          case kAudioPlugInPropertyBundleID: string = CFSTR(Bundle); break;
          case kAudioObjectPropertyOwnedObjects:
          case kAudioPlugInPropertyDeviceList: value = devices; *size = sizeof(devices); break;
          case kAudioPlugInPropertyTranslateUIDToDevice:
            if (data) {
              if (!qualifier || qualifierSize != sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
              CFStringRef query = *(const CFStringRef *)qualifier;
              if (query && CFEqual(query, CFSTR(Bundle ".input"))) number = Mic;
              if (query && CFEqual(query, CFSTR(Bundle ".feed"))) number = Feed;
            }
            break;
          case kAudioPlugInPropertyBoxList:
          case kAudioPlugInPropertyClockDeviceList: *size = 0; break;
          case kAudioPlugInPropertyTranslateUIDToBox:
          case kAudioPlugInPropertyTranslateUIDToClockDevice: break;
          default: return kAudioHardwareUnknownPropertyError;
        }
      } else if (id == Mic || id == Feed) {
        switch (key) {
          case kAudioDevicePropertyDeviceUID:
          case kAudioDevicePropertyModelUID: string = uid; break;
          case kAudioDevicePropertyTransportType: number = kAudioDeviceTransportTypeVirtual; break;
          case kAudioDevicePropertyRelatedDevices: number = id; break;
          case kAudioDevicePropertyDeviceIsAlive: number = 1; break;
          case kAudioDevicePropertyDeviceIsRunning: number = clients[id - Mic] != 0; break;
          case kAudioDevicePropertyDeviceCanBeDefaultDevice: number = input && matches; break;
          case kAudioDevicePropertyIsHidden: number = !input; break;
          case kAudioObjectPropertyOwnedObjects:
          case kAudioDevicePropertyStreams:
            number = input ? InputStream : OutputStream;
            if (!matches) *size = 0;
            break;
          case kAudioObjectPropertyControlList: *size = 0; break;
          case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
          case kAudioDevicePropertyClockDomain:
          case kAudioDevicePropertyLatency:
          case kAudioDevicePropertySafetyOffset: break;
          case kAudioDevicePropertyNominalSampleRate:
            value = &format.mSampleRate; *size = sizeof(Float64); break;
          case kAudioDevicePropertyAvailableNominalSampleRates:
            value = &rate; *size = sizeof(rate); break;
          case kAudioDevicePropertyZeroTimeStampPeriod: number = Period; break;
          default: return kAudioHardwareUnknownPropertyError;
        }
      } else {
        switch (key) {
          case kAudioObjectPropertyOwnedObjects: *size = 0; break;
          case kAudioStreamPropertyIsActive:
          case kAudioStreamPropertyStartingChannel: number = 1; break;
          case kAudioStreamPropertyDirection: number = input; break;
          case kAudioStreamPropertyTerminalType:
            number = input ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeLine;
            break;
          case kAudioStreamPropertyLatency: break;
          case kAudioStreamPropertyVirtualFormat:
          case kAudioStreamPropertyPhysicalFormat: value = &format; *size = sizeof(format); break;
          case kAudioStreamPropertyAvailableVirtualFormats:
          case kAudioStreamPropertyAvailablePhysicalFormats:
            value = &ranged; *size = sizeof(ranged); break;
          default: return kAudioHardwareUnknownPropertyError;
        }
      }
  }
  if (string) { value = &string; *size = sizeof(string); }
  if (data) {
    if (capacity < *size) return kAudioHardwareBadPropertySizeError;
    memcpy(data, value, *size);
  }
  return noErr;
}

static Boolean has(Driver d, ID id, pid_t pid, Address a) {
  UInt32 size;
  return property(id, a, 0, NULL, 0, &size, NULL) == noErr;
}
static OSStatus settable(Driver d, ID id, pid_t pid, Address a, Boolean *result) {
  *result = false;
  return has(d, id, pid, a) ? noErr : kAudioHardwareUnknownPropertyError;
}
static OSStatus sizeOf(Driver d, ID id, pid_t pid, Address a, UInt32 n, const void *q, UInt32 *size) {
  return property(id, a, n, q, 0, size, NULL);
}
static OSStatus get(Driver d, ID id, pid_t pid, Address a, UInt32 n, const void *q,
                    UInt32 capacity, UInt32 *size, void *data) {
  return property(id, a, n, q, capacity, size, data);
}
static OSStatus set(Driver d, ID id, pid_t pid, Address a, UInt32 n, const void *q,
                    UInt32 size, const void *data) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus create(Driver d, CFDictionaryRef desc, const AudioServerPlugInClientInfo *client,
                       ID *id) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus destroy(Driver d, ID id) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus client(Driver d, ID id, const AudioServerPlugInClientInfo *info) { return noErr; }
static OSStatus change(Driver d, ID id, UInt64 action, void *info) { return noErr; }

static _Atomic ULONG refs = 1;
static ULONG retain(void *d) { return ++refs; }
static ULONG release(void *d) { return --refs; }
static HRESULT query(void *d, REFIID iid, LPVOID *result) {
  if (!result) return E_POINTER;
  CFUUIDRef uuid = CFUUIDCreateFromUUIDBytes(NULL, iid);
  Boolean ok = CFEqual(uuid, IUnknownUUID) || CFEqual(uuid, kAudioServerPlugInDriverInterfaceUUID);
  CFRelease(uuid);
  *result = ok ? d : NULL;
  if (ok) retain(d);
  return ok ? S_OK : E_NOINTERFACE;
}

void *MicrophoneFactory(CFAllocatorRef allocator, CFUUIDRef type) {
  static AudioServerPlugInDriverInterface interface = {
    NULL, query, retain, release, initialize, create, destroy, client, client, change, change,
    has, settable, sizeOf, get, set, start, stop, timestamp, willDo, boundary, process, boundary
  };
  static AudioServerPlugInDriverInterface *instance = &interface;
  return CFEqual(type, kAudioServerPlugInTypeUUID) ? &instance : NULL;
}
