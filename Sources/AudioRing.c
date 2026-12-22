#include "AudioRing.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

// Exactly one producer and one consumer. Neither Core Audio callback waits,
// allocates, or touches the socket. Counts are frames, not samples.
enum { Capacity = 8192, Mask = Capacity - 1 };
struct AudioRing {
  _Atomic uint32_t write, read, underruns, drops;
  uint32_t waiting, starved;
  bool primed;
  float pcm[Capacity][2];
};

AudioRing *AudioRingCreate(void) { return calloc(1, sizeof(AudioRing)); }
void AudioRingDestroy(AudioRing *r) { free(r); }
uint32_t AudioQueued(const AudioRing *r) {
  uint32_t read = atomic_load_explicit(&r->read, memory_order_acquire);
  return atomic_load_explicit(&r->write, memory_order_acquire) - read;
}
uint32_t AudioUnderruns(const AudioRing *r) { return r->underruns; }
uint32_t AudioDrops(const AudioRing *r) { return r->drops; }

static bool push(AudioRing *r, const float *left, const float *right, uint32_t n) {
  if (!left || !n || n > Capacity - AudioQueued(r)) {
    r->drops++;
    return false;
  }
  uint32_t w = r->write;
  if (right) {
    for (uint32_t i = 0; i < n; ++i) {
      float *p = r->pcm[(w + i) & Mask];
      p[0] = left[i];
      p[1] = right[i];
    }
  } else {
    uint32_t first = Capacity - (w & Mask);
    if (first > n) first = n;
    memcpy(r->pcm[w & Mask], left, first * sizeof(*r->pcm));
    memcpy(r->pcm, left + 2 * first, (n - first) * sizeof(*r->pcm));
  }
  atomic_store_explicit(&r->write, w + n, memory_order_release);
  return true;
}

bool AudioWrite(AudioRing *r, const float *stereo, uint32_t n) {
  return push(r, stereo, NULL, n);
}

bool AudioWriteMono(AudioRing *r, const float *mono, uint32_t n) {
  return push(r, mono, mono, n);
}

void AudioCaptureInput(AudioRing *r, const AudioBufferList *input) {
  if (!input || !input->mNumberBuffers) return;
  const AudioBuffer *b = input->mBuffers;
  if (input->mNumberBuffers == 1 && b->mNumberChannels == 2)
    AudioWrite(r, b->mData, b->mDataByteSize / 8);
  else if (input->mNumberBuffers == 2 && b[0].mNumberChannels == 1 &&
           b[1].mNumberChannels == 1 && b[1].mData &&
           b[0].mDataByteSize == b[1].mDataByteSize)
    push(r, b[0].mData, b[1].mData, b[0].mDataByteSize / 4);
}

// Trim stale data on the consumer side only, never overwrite a live read.
static uint32_t trim(AudioRing *r, uint32_t target) {
  uint32_t queued = AudioQueued(r);
  if (queued > target * 3) {
    r->read += queued - target;
    r->drops++;
    return target;
  }
  return queued;
}

bool AudioRead(AudioRing *r, float *stereo, uint32_t n) {
  if (!n || n > Capacity || trim(r, 2 * n) < n) return false;
  uint32_t pos = r->read, first = Capacity - (pos & Mask);
  if (first > n) first = n;
  memcpy(stereo, r->pcm[pos & Mask], first * sizeof(*r->pcm));
  memcpy(stereo + 2 * first, r->pcm, (n - first) * sizeof(*r->pcm));
  atomic_store_explicit(&r->read, pos + n, memory_order_release);
  return true;
}

bool AudioReadMono(AudioRing *r, float *mono, uint32_t n) {
  // A single capture callback can exceed six network blocks. Drain the whole
  // burst here and let the receiver trim stale samples at playback.
  if (!n || n > Capacity || AudioQueued(r) < n) return false;
  uint32_t pos = r->read;
  for (uint32_t i = 0; i < n; ++i) mono[i] = r->pcm[(pos + i) & Mask][0];
  atomic_store_explicit(&r->read, pos + n, memory_order_release);
  return true;
}

static bool render(AudioRing *r, AudioBufferList *output, uint32_t n, uint32_t target, bool mono) {
  if (!output) return false;
  AudioBuffer *b = output->mBuffers;
  if (target < n) target = n;
  uint32_t queued = trim(r, target);
  if (output->mNumberBuffers != (mono ? 1u : 2u) || !b[0].mData || !n ||
      b[0].mNumberChannels != 1 || n > b[0].mDataByteSize / 4 ||
      (!mono && (!b[1].mData || n > b[1].mDataByteSize / 4)) ||
      queued < (r->primed ? n : target)) {
    for (uint32_t i = 0; i < output->mNumberBuffers; ++i)
      if (b[i].mData) memset(b[i].mData, 0, b[i].mDataByteSize);
    if (r->primed) r->underruns++;
    r->primed = false;
    // Keep a partial callback through jitter. If capture goes quiet while
    // keepalives continue, expire only samples that sat still for ~240 ms.
    if (queued != r->waiting) r->starved = 0;
    r->waiting = queued;
    if (queued && (r->starved += n) >= 8 * target) {
      r->read += queued;
      r->drops++;
      r->starved = r->waiting = 0;
    }
    return false;
  }
  r->starved = r->waiting = 0;
  r->primed = true;
  uint32_t pos = r->read;
  float *left = b[0].mData, *right = mono ? NULL : b[1].mData;
  for (uint32_t i = 0; i < n; ++i) {
    float *p = r->pcm[(pos + i) & Mask];
    left[i] = p[0];
    if (right) right[i] = p[1];
  }
  atomic_store_explicit(&r->read, pos + n, memory_order_release);
  return true;
}

bool AudioRenderStereo(AudioRing *r, AudioBufferList *output, uint32_t n, uint32_t target) {
  return render(r, output, n, target, false);
}

void AudioRenderMono(AudioRing *r, AudioBufferList *output, uint32_t target) {
  if (output && output->mNumberBuffers)
    render(r, output, output->mBuffers[0].mDataByteSize / sizeof(float), target, true);
}
