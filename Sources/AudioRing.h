#pragma once
#include <CoreAudio/CoreAudioTypes.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct AudioRing AudioRing;
AudioRing *AudioRingCreate(void);
void AudioRingDestroy(AudioRing *ring);
uint32_t AudioQueued(const AudioRing *ring);
uint32_t AudioUnderruns(const AudioRing *ring);
uint32_t AudioDrops(const AudioRing *ring);
bool AudioWrite(AudioRing *ring, const float *stereo, uint32_t frames);
bool AudioRead(AudioRing *ring, float *stereo, uint32_t frames);
bool AudioWriteMono(AudioRing *ring, const float *mono, uint32_t frames);
bool AudioReadMono(AudioRing *ring, float *mono, uint32_t frames);
void AudioRenderMono(AudioRing *ring, AudioBufferList *output, uint32_t target);
void AudioCaptureInput(AudioRing *ring, const AudioBufferList *input);
bool AudioRenderStereo(AudioRing *ring, AudioBufferList *output, uint32_t frames, uint32_t target);
