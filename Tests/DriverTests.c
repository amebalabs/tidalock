// Exercise the actual bundle through its HAL interface without installing it,
// changing the system audio route, or opening a microphone.
#include <CoreAudio/AudioServerPlugIn.h>
#include <assert.h>
#include <stdio.h>
#include <string.h>

static AudioServerPlugInDriverRef driver;
static UInt32 readNumber(AudioObjectID object, UInt32 selector, UInt32 scope, CFStringRef uid) {
  AudioObjectPropertyAddress property = {selector, scope, kAudioObjectPropertyElementMain};
  UInt32 value, size;
  assert((*driver)->HasProperty(driver, object, 0, &property));
  assert((*driver)->GetPropertyData(driver, object, 0, &property, uid ? sizeof(uid) : 0,
                                    uid ? &uid : NULL, sizeof(value), &size, &value) == noErr);
  assert(size == sizeof(value));
  return value;
}

int main(int argc, char **argv) {
  assert(argc == 2);
  CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (UInt8 *)argv[1], strlen(argv[1]), true);
  CFPlugInRef plugin = CFPlugInCreate(NULL, url);
  assert(plugin);
  CFArrayRef factories = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, plugin);
  assert(factories && CFArrayGetCount(factories) == 1);
  driver = CFPlugInInstanceCreate(NULL, CFArrayGetValueAtIndex(factories, 0), kAudioServerPlugInTypeUUID);
  assert(driver);
  AudioServerPlugInHostInterface host = {0};
  assert((*driver)->Initialize(driver, &host) == noErr);

  UInt32 global = kAudioObjectPropertyScopeGlobal;
  UInt32 lookup = kAudioPlugInPropertyTranslateUIDToDevice;
  AudioObjectID mic = readNumber(kAudioObjectPlugInObject, lookup, global,
                                CFSTR("com.melonamin.tidalock.microphone.input"));
  AudioObjectID feed = readNumber(kAudioObjectPlugInObject, lookup, global,
                                 CFSTR("com.melonamin.tidalock.microphone.feed"));
  assert(mic && feed && mic != feed);
  assert(!readNumber(kAudioObjectPlugInObject, lookup, global, CFSTR("unknown")));
  assert(!readNumber(mic, kAudioDevicePropertyIsHidden, global, NULL));
  assert(readNumber(feed, kAudioDevicePropertyIsHidden, global, NULL));
  assert(readNumber(mic, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeInput, NULL));
  assert(!readNumber(feed, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeOutput, NULL));
  AudioObjectID input = readNumber(mic, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, NULL);
  AudioObjectID output = readNumber(feed, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, NULL);
  assert(readNumber(input, kAudioStreamPropertyDirection, global, NULL) == 1);
  assert(readNumber(output, kAudioStreamPropertyDirection, global, NULL) == 0);
  UInt32 period = readNumber(mic, kAudioDevicePropertyZeroTimeStampPeriod, global, NULL);
  assert((*driver)->StartIO(driver, feed, 1) == noErr);
  assert((*driver)->StartIO(driver, mic, 2) == noErr);
  float voice[480], received[480];
  for (int i = 0; i < 480; i++) voice[i] = (float)i / 480;
  AudioServerPlugInIOCycleInfo cycle = {0};
  cycle.mOutputTime.mSampleTime = period - 47;
  cycle.mInputTime.mSampleTime = cycle.mOutputTime.mSampleTime;
  assert((*driver)->DoIOOperation(driver, feed, output, 1, kAudioServerPlugInIOOperationWriteMix,
                                 480, &cycle, voice, NULL) == noErr);
  assert((*driver)->DoIOOperation(driver, mic, input, 2, kAudioServerPlugInIOOperationReadInput,
                                 480, &cycle, received, NULL) == noErr);
  assert(memcmp(voice, received, sizeof(voice)) == 0);
  cycle.mInputTime.mSampleTime += period;
  assert((*driver)->DoIOOperation(driver, mic, input, 2, kAudioServerPlugInIOOperationReadInput,
                                 480, &cycle, received, NULL) == noErr);
  for (int i = 0; i < 480; i++) assert(received[i] == 0);
  assert((*driver)->StopIO(driver, mic, 2) == noErr);
  assert((*driver)->StopIO(driver, feed, 1) == noErr);
  (*driver)->Release(driver);
  CFRelease(factories);
  CFRelease(plugin);
  CFRelease(url);
  puts("PASS microphone driver registration, default eligibility, hidden feed, wrap and silence");
}
