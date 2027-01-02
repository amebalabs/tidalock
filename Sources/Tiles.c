#include "Tiles.h"
#include <arm_neon.h>
#include <compression.h>
#include <dispatch/dispatch.h>
#include <stdlib.h>
#include <string.h>

enum {
  W = DSSTileWidth,
  H = DSSTileHeight,
  Columns = DSSColumns,
  Rows = DSSRows,
  Width = W * Columns,
  Height = H * Rows,
  TileBytes = W * H * 4,
  Solid = 0xffff,
  RGB = 0x8000
};

// Wire format on Apple silicon (little endian). A motion vector followed by
// strictly increasing tile IDs. Rectangles are relative to the tile. Size zero
// copies the shifted rectangle from the previous *complete* frame. A solid
// carries one BGRA value. Values above 0x8000 flag packed opaque colors.
// Otherwise the bytes are raw or a smaller LZ4 block.
typedef struct {
  int16_t dx, dy;
} Motion;
typedef struct {
  uint16_t index, size;
  uint8_t x, y, w, h;
} Record;
_Static_assert(sizeof(Record) == 8 && sizeof(Motion) == 4, "Wire layout");

static inline const uint8_t *at(DSSImage image, int x, int y) {
  return (const uint8_t *)image.pixels + y * image.pitch + x * 4;
}
static inline bool inside(int width, int height, int x, int y, int w, int h) {
  return x >= 0 && x + w <= width && y >= 0 && y + h <= height;
}
static bool equalRect(const uint8_t *a, size_t sa, const uint8_t *b, size_t sb,
                      int w, int h) {
  for (int i = 0; i < h; ++i)
    if (memcmp(a + i * sa, b + i * sb, w * 4))
      return false;
  return true;
}
static void copyRect(uint8_t *dst, size_t ds, const uint8_t *src, size_t ss,
                     int w, int h) {
  for (int i = 0; i < h; ++i)
    memcpy(dst + i * ds, src + i * ss, w * 4);
}

// Index a few horizontal lines of the reference and probe along perpendicular
// lines in the new frame. A large moving window intersects both sets of lines,
// even when it travels hundreds of pixels diagonally between two captures.
// The hash is only a search accelerator. All copied rectangles are verified.
enum {
  Entries = 32768,
  SampleLimit = 96,
  CandidateLimit = 64,
  // The widest comparison starts at x + 207 and spans 24 pixels.
  LandmarkWidth = 232,
  LandmarkHeight = 209,
  SearchPasses = 8
};

// Flat two-color patterns can match at dozens of offsets. Avoid accepting
// one as the motion of the entire desktop before inspecting textured areas.
static bool textured(const uint8_t *p) {
  uint32_t first, second;
  memcpy(&first, p, 4);
  second = first;
  for (int i = 1; i < 16; ++i) {
    uint32_t v;
    memcpy(&v, p + 4 * i, 4);
    if (v != first) {
      if (second != first && second != v)
        return true;
      second = v;
    }
  }
  return false;
}

// A four-pixel hash loses smooth fills and repeated gradients. Distant
// samples in both directions make offsets distinctive on those surfaces.
static inline unsigned landmark(const uint8_t *p, size_t pitch) {
  uint32_t a, b, c, d;
  memcpy(&a, p, 4);
  memcpy(&b, p + 207 * 4 + pitch * 8, 4);
  memcpy(&c, p + 59 * 4 + pitch * 208, 4);
  memcpy(&d, p + 143 * 4 + pitch * 119, 4);
  uint8x16_t q = vreinterpretq_u8_u32((uint32x4_t){a, b, c, d});
  uint8x16_t first = vreinterpretq_u8_u32(vdupq_n_u32(a));
  if (vmaxvq_u8(vabdq_u8(q, first)) < 12)
    return 0;
  uint32_t h =
      a * 0x9e3779b1u ^ b * 0x85ebca77u ^ c * 0xc2b2ae3du ^ d * 0x27d4eb2fu;
  return (h ^ (h >> 16)) & (Entries - 1);
}

// Score candidate offsets on changed regions spread across the screen.
// A repeating gradient can have the same 32-by-4 pattern at many offsets.
typedef struct {
  struct {
    int x, y;
  } samples[SampleLimit];
  Motion tried[CandidateLimit], best;
  int width, height, count, checked, score;
} Votes;

// Stop when a candidate covers almost all sampled changes or the search
// budget is exhausted. The encoder still verifies every reused pixel.
static bool consider(Votes *v, DSSImage now, DSSImage old, Motion m) {
  if ((!m.dx && !m.dy) || !v->count)
    return false;
  for (int i = 0; i < v->checked; i++)
    if (v->tried[i].dx == m.dx && v->tried[i].dy == m.dy)
      return false;
  if (v->checked >= CandidateLimit)
    return true;
  v->tried[v->checked++] = m;
  int score = 0;
  for (int i = 0; i < v->count; i++) {
    int x = v->samples[i].x, y = v->samples[i].y;
    if (inside(v->width, v->height, x + m.dx, y + m.dy, 32, 4) &&
        equalRect(at(now, x, y), now.pitch, at(old, x + m.dx, y + m.dy),
                  old.pitch, 32, 4))
      score++;
  }
  if (score > v->score) {
    v->score = score;
    v->best = m;
  }
  return score * 10 >= v->count * 9;
}

// Ignore slight color variations on flat surfaces when scoring movement.
static inline bool contrast(const uint8_t *p) {
  uint8x16x4_t pixels = vld4q_u8(p);
  for (int c = 0; c < 3; c++) {
    if (vmaxvq_u8(pixels.val[c]) - vminvq_u8(pixels.val[c]) >= 12)
      return true;
  }
  return false;
}
static Motion translation(DSSImage now, DSSImage old, const uint64_t *dirty,
                          int *table, Motion hint, int width, int height) {
  Motion none = {0};
  if (!old.pixels)
    return none;
  int area = 0;
  for (int i = 0; i < Rows; ++i)
    area += __builtin_popcountll(dirty[i]);
  if (area < 8)
    return none;

  // Keep the fixed wire grid but exclude samples beyond a clipped edge.
  Votes votes = {.width = width, .height = height};
  for (int i = 0; i < Rows * Columns && votes.count < SampleLimit; ++i) {
    int id = (i * 487 + 939) % (Rows * Columns);
    int col = id % Columns, row = id / Columns;
    if (!(dirty[row] & (1ULL << col)))
      continue;
    int x = col * W + 17 + (row * 37 + col * 11) % 64,
        y = row * H + 12 + (row * 29 + col * 17) % 38;
    if (!inside(width, height, x, y, 32, 4))
      continue;
    if (!memcmp(at(now, x, y), at(old, x, y), 128) || !contrast(at(now, x, y)))
      continue;
    votes.samples[votes.count].x = x;
    votes.samples[votes.count++].y = y;
  }
  if (!votes.count)
    return none;
  if (consider(&votes, now, old, hint))
    return votes.best;
  // Check vertical scrolling and short drags first.
  int probes = 0;
  for (int i = 0; i < votes.count && probes < 8; i++) {
    int x = votes.samples[i].x, y = votes.samples[i].y;
    const uint8_t *p = at(now, x, y);
    if (!textured(p) || !memcmp(p, at(old, x, y), 32))
      continue;
    probes++;
    for (int d = 1; d <= 320; ++d) {
      if (y >= d &&
          equalRect(p, now.pitch, at(old, x, y - d), old.pitch, 32, 4)) {
        if (consider(&votes, now, old, (Motion){0, -d}))
          return votes.best;
        goto next;
      }
      if (y + d <= height - 4 &&
          equalRect(p, now.pitch, at(old, x, y + d), old.pitch, 32, 4)) {
        if (consider(&votes, now, old, (Motion){0, d}))
          return votes.best;
        goto next;
      }
    }
    // Common drag distances. This also catches text with repetitive
    // four-pixel fingerprints that would evict one another in the index.
    for (int step = 0; step <= 96; ++step) {
      int yy = y + ((step & 1) ? -(step + 1) / 2 : step / 2);
      if (yy < 0 || yy > height - 4)
        continue;
      for (int xx = x < 64 ? 0 : x - 64; xx <= x + 64 && xx <= width - 32;
           ++xx) {
        const uint8_t *q = at(old, xx, yy);
        if (!memcmp(p, q, 16) && equalRect(p, now.pitch, q, old.pitch, 32, 4)) {
          if (consider(&votes, now, old, (Motion){xx - x, yy - y}))
            return votes.best;
          goto next;
        }
      }
    }
  next:;
  }
  if (area < 24)
    return votes.best;
  memset(table, 0, Entries * sizeof(*table));
  for (int y = 81; y <= height - LandmarkHeight; y += 157) {
    if (!dirty[y / H])
      continue;
    const uint8_t *p = at(old, 0, y);
    for (int x = 0; x <= width - LandmarkWidth; ++x) {
      unsigned key = landmark(p + x * 4, old.pitch);
      if (key)
        table[key] = y * width + x;
    }
  }
  // Search every eighth line first. Each pass spans the whole desktop,
  // so a repeated pattern near the top cannot consume the entire search.
  for (int pass = 0; pass < SearchPasses; pass++) {
    for (int y = pass; y <= height - LandmarkHeight; y += SearchPasses) {
      if (!dirty[y / H])
        continue;
      for (int x = 93; x <= width - LandmarkWidth; x += 153) {
        if (!(dirty[y / H] & (1ULL << (x / W))))
          continue;
        const uint8_t *p = at(now, x, y);
        if (!memcmp(p, at(old, x, y), 32) || !contrast(p))
          continue;
        const int index = table[landmark(p, now.pitch)];
        if (!index)
          continue;
        int xx = index % width, yy = index / width;
        if ((x == xx && y == yy) ||
            !equalRect(p, now.pitch, at(old, xx, yy), old.pitch, 32, 4) ||
            memcmp(p + 207 * 4 + now.pitch * 8, at(old, xx + 207, yy + 8),
                   96) ||
            memcmp(p + 59 * 4 + now.pitch * 208, at(old, xx + 59, yy + 208),
                   64) ||
            memcmp(p + 143 * 4 + now.pitch * 119, at(old, xx + 143, yy + 119),
                   64))
          continue;
        if (consider(&votes, now, old, (Motion){xx - x, yy - y}))
          return votes.best;
      }
    }
    if (votes.score * 20 > votes.count * 13)
      break;
  }
  return votes.best;
}

// Lossless 16-pixel groups for opaque, high-detail imagery. Each of G, B-G,
// R-G is represented by a constant, a base plus 4-bit offsets, or 16 bytes.
// The color transform wraps in both directions. It never rounds or subsamples.
static inline unsigned writeChannel(uint8_t **p, uint8x16_t v) {
  uint8_t min = vminvq_u8(v), max = vmaxvq_u8(v);
  if (max == min) {
    *(*p)++ = min;
    return 0;
  }
  if (max - min < 16) {
    *(*p)++ = min;
    uint8x16_t residual = vsubq_u8(v, vdupq_n_u8(min));
    vst1_u8(*p, vorr_u8(vget_low_u8(residual),
                        vshl_n_u8(vget_high_u8(residual), 4)));
    *p += 8;
    return 1;
  }
  vst1q_u8(*p, v);
  *p += 16;
  return 2;
}

static size_t packRGB(uint8_t *out, const uint8_t *src, size_t size) {
  if (size < 1024 || size % 64)
    return 0;
  // LZ4 is much better on text or flat fills. Probe across the tile.
  int repeats = 0;
  for (size_t i = 0; i < 32; ++i) {
    const uint8_t *a = src + ((i * (size / 4 - 1)) / 32) * 4;
    repeats += !memcmp(a, a + 4, 4);
  }
  if (repeats > 9)
    return 0;
  uint8_t *p = out;
  uint8x16_t bias = vdupq_n_u8(128);
  uint8x16_t alpha = vdupq_n_u8(255);
  for (size_t i = 0; i < size; i += 64) {
    uint8x16x4_t bgra = vld4q_u8(src + i);
    alpha = vandq_u8(alpha, bgra.val[3]);
    uint8x16_t base = vsubq_u8(bgra.val[1], bias);
    uint8_t *tag = p++;
    unsigned g = writeChannel(&p, bgra.val[1]);
    unsigned b = writeChannel(&p, vsubq_u8(bgra.val[0], base));
    unsigned r = writeChannel(&p, vsubq_u8(bgra.val[2], base));
    *tag = g | (b << 2) | (r << 4);
  }
  return vminvq_u8(alpha) == 255 ? p - out : 0;
}

static inline bool readChannel(const uint8_t **p, const uint8_t *end,
                               unsigned type, uint8x16_t *v) {
  if (type == 0) {
    if (*p == end)
      return false;
    *v = vdupq_n_u8(*(*p)++);
  } else if (type == 1) {
    if (end - *p < 9)
      return false;
    uint8x16_t min = vdupq_n_u8(*(*p)++);
    uint8x8_t offsets = vld1_u8(*p);
    *p += 8;
    *v = vaddq_u8(min, vcombine_u8(vand_u8(offsets, vdup_n_u8(15)),
                                   vshr_n_u8(offsets, 4)));
  } else if (type == 2) {
    if (end - *p < 16)
      return false;
    *v = vld1q_u8(*p);
    *p += 16;
  } else
    return false;
  return true;
}

static bool unpackRGB(uint8_t *out, size_t bytes, const uint8_t *p,
                      size_t length) {
  const uint8_t *end = p + length;
  if (bytes % 64)
    return false;
  for (size_t i = 0; i < bytes; i += 64) {
    if (p == end)
      return false;
    unsigned tag = *p++;
    uint8x16_t g, b, r;
    if (!readChannel(&p, end, tag & 3, &g) ||
        !readChannel(&p, end, (tag >> 2) & 3, &b) ||
        !readChannel(&p, end, tag >> 4, &r))
      return false;
    uint8x16_t base = vsubq_u8(g, vdupq_n_u8(128));
    uint8x16x4_t bgra = {
        {vaddq_u8(b, base), g, vaddq_u8(r, base), vdupq_n_u8(255)}};
    vst4q_u8(out + i, bgra);
  }
  return p == end;
}

typedef struct {
  size_t size;
  uint8_t *scratch;
  uint8_t packed[TileBytes];
  uint8_t data[DSSRowCapacity];
} Lane;

struct DSSTiles {
  int width, height;
  DSSImage image, previous;
  const uint64_t *dirty;
  Motion shift;
  int table[Entries];
  Lane lanes[Rows];
  uint8_t packet[DSSPacketLimit];
};
DSSTiles *DSSCreateTiles(void) {
  DSSTiles *t = calloc(1, sizeof(DSSTiles));
  if (!t)
    return NULL;
  t->width = Width;
  t->height = Height;
  size_t size = compression_encode_scratch_buffer_size(COMPRESSION_LZ4_RAW);
  for (int i = 0; i < Rows; ++i) {
    t->lanes[i].scratch = malloc(size);
    if (!t->lanes[i].scratch) {
      DSSFreeTiles(t);
      return NULL;
    }
  }
  return t;
}
bool DSSSetExtent(DSSTiles *t, size_t width, size_t height) {
  if (!t || !width || width > Width || !height || height > Height)
    return false;
  t->width = (int)width;
  t->height = (int)height;
  return true;
}

void DSSFreeTiles(DSSTiles *t) {
  if (!t)
    return;
  for (int i = 0; i < Rows; ++i)
    free(t->lanes[i].scratch);
  free(t);
}

// Trim matching rows and columns. Most caret changes fit in a few hundred
// bytes. This also isolates the moving part of a tile at the edge of a window.
static bool trim(Record *r, const uint8_t *a, size_t sa, const uint8_t *b,
                 size_t sb) {
  const int w = r->w, h = r->h;
  int y = 0, bottom = h, left = w, right = 0;
  while (y < h && !memcmp(a + y * sa, b + y * sb, w * 4))
    y++;
  if (y == h)
    return false;
  while (bottom > y + 1 &&
         !memcmp(a + (bottom - 1) * sa, b + (bottom - 1) * sb, w * 4))
    bottom--;
  for (int i = y; i < bottom && (left || right < w); ++i) {
    const uint8_t *s = a + i * sa, *d = b + i * sb;
    for (int x = 0; x < left; x++) {
      if (memcmp(s + x * 4, d + x * 4, 4)) {
        left = x;
        break;
      }
    }
    for (int x = w; x > right; x--) {
      if (memcmp(s + (x - 1) * 4, d + (x - 1) * 4, 4)) {
        right = x;
        break;
      }
    }
  }
  r->x = left;
  r->y = y;
  r->w = right - left;
  r->h = bottom - y;
  return true;
}

static void encodeRow(void *context, size_t row) {
  DSSTiles *t = context;
  Lane *lane = &t->lanes[row];
  size_t size = 0;
  DSSImage now = t->image, old = t->previous;
  const int dx = t->shift.dx, dy = t->shift.dy;
  if (row * H >= (size_t)t->height) {
    lane->size = 0;
    return;
  }
  size_t lines = t->height - row * H;
  if (old.pixels && now.pitch == (size_t)t->width * 4 && old.pitch == now.pitch &&
      t->dirty[row] == UINT64_MAX &&
      !memcmp(at(now, 0, row * H), at(old, 0, row * H), now.pitch * (lines < H ? lines : H))) {
    lane->size = 0;
    return;
  }
  for (int col = 0; col < Columns; ++col) {
    if (old.pixels && !(t->dirty[row] & (1ULL << col)))
      continue;
    int x = col * W, y = (int)row * H;
    if (x >= t->width)
      break;
    Record record = {row * Columns + col, 0, 0, 0,
                     t->width - x < W ? t->width - x : W,
                     t->height - y < H ? t->height - y : H};
    const uint8_t *src = at(now, x, y);
    if (old.pixels) {
      // Promote a fully shifted tile to one copy. Adjacent copies can be
      // combined into long sequential reads on the viewer.
      if ((dx || dy) && inside(t->width, t->height, x + dx, y + dy, record.w, record.h) &&
          equalRect(src, now.pitch, at(old, x + dx, y + dy), old.pitch,
                    record.w, record.h)) {
        memcpy(lane->data + size, &record, sizeof(record));
        size += sizeof(record);
        continue;
      }
      if (!trim(&record, src, now.pitch, at(old, x, y), old.pitch))
        continue;
      x += record.x;
      y += record.y;
      src = at(now, x, y);
      if ((dx || dy) && inside(t->width, t->height, x + dx, y + dy, record.w, record.h) &&
          equalRect(src, now.pitch, at(old, x + dx, y + dy), old.pitch,
                    record.w, record.h)) {
        memcpy(lane->data + size, &record, sizeof(record));
        size += sizeof(record);
        continue;
      }
    }
    const size_t bytes = record.w * record.h * 4;
    uint8_t *out = lane->data + size + sizeof(record);
    copyRect(lane->packed, record.w * 4, src, now.pitch, record.w, record.h);
    size_t n;
    if (!memcmp(lane->packed, lane->packed + 4, bytes - 4)) {
      memcpy(out, lane->packed, 4);
      record.size = Solid;
      n = 4;
    } else if ((n = packRGB(out, lane->packed, bytes))) {
      record.size = RGB | n;
    } else {
      n = compression_encode_buffer(out, bytes - 1, lane->packed, bytes,
                                    lane->scratch, COMPRESSION_LZ4_RAW);
      if (!n) {
        memcpy(out, lane->packed, bytes);
        n = bytes;
      }
      record.size = n;
    }
    memcpy(lane->data + size, &record, sizeof(record));
    size += sizeof(record) + n;
  }
  lane->size = size;
}

size_t DSSEncode(DSSTiles *t, DSSImage image, DSSImage previous,
                 const uint64_t *dirty, const void **output) {
  if (!t || !dirty || !output || !image.pixels || image.pitch < (size_t)t->width * 4 ||
      (previous.pixels && previous.pitch < (size_t)t->width * 4))
    return 0;
  t->image = image;
  t->previous = previous;
  t->dirty = dirty;
  t->shift = translation(image, previous, dirty, t->table, t->shift,
                         t->width, t->height);
  memcpy(t->packet, &t->shift, sizeof(Motion));
  dispatch_apply_f(Rows, DISPATCH_APPLY_AUTO, t, encodeRow);
  t->image = t->previous = (DSSImage){0};
  t->dirty = NULL;
  size_t bytes = sizeof(Motion);
  for (int i = 0; i < Rows; ++i) {
    Lane *lane = &t->lanes[i];
    memcpy(t->packet + bytes, lane->data, lane->size);
    bytes += lane->size;
  }
  *output = t->packet;
  return bytes;
}

typedef struct {
  uint8_t *out;
  const uint8_t *previous;
  const uint64_t *stale;
  Motion shift;
  int width, height, pitch, columns;
  struct {
    const uint8_t *start;
    uint64_t changes;
    bool invalid;
  } rows[128];
} Decode;

static void decodeRow(void *context, size_t row) {
  Decode *d = context;
  uint64_t mask = d->rows[row].changes | d->stale[row];
  if (!mask)
    return;
  const uint8_t *p = d->rows[row].start;
  uint8_t scratch[TileBytes + 1];
  for (int col = 0; col < d->columns; ++col) {
    uint64_t bit = 1ULL << col;
    if (!(mask & bit))
      continue;
    int x = col * W, y = (int)row * H;
    const int tw = d->width - x < W ? d->width - x : W;
    const int th = d->height - y < H ? d->height - y : H;
    if (tw <= 0) break;
    int start = y * d->pitch + x * 4;
    Record r = {0};
    if (d->rows[row].changes & bit) {
      memcpy(&r, p, sizeof(Record));
      p += sizeof(Record);
    }
    if ((d->stale[row] & bit) && (r.w < tw || r.h < th))
      copyRect(d->out + start, d->pitch, d->previous + start, d->pitch, tw, th);
    if (!r.w)
      continue;
    x += r.x;
    y += r.y;
    uint8_t *dst = d->out + y * d->pitch + x * 4;
    int span = r.w;
    if (r.w == W && r.h == H && (!r.size || r.size == Solid)) {
      int step = r.size == Solid ? 4 : 0;
      while (col + 1 < d->columns &&
             (d->rows[row].changes & (1ULL << (col + 1)))) {
        Record next;
        memcpy(&next, p + step, sizeof(Record));
        if (next.w != W || next.h != H || r.size != next.size ||
            (step && memcmp(p, p + step + sizeof(Record), 4)))
          break;
        ++col;
        span += W;
        p += step + sizeof(Record);
      }
    }
    if (!r.size) {
      copyRect(dst, d->pitch,
               d->previous + (y + d->shift.dy) * d->pitch + (x + d->shift.dx) * 4,
               d->pitch, span, r.h);
    } else if (r.size == Solid) {
      for (int i = 0; i < r.h; ++i)
        memset_pattern4(dst + i * d->pitch, p, span * 4);
      p += 4;
    } else {
      const size_t bytes = r.w * r.h * 4;
      const uint8_t *tile = p;
      if (r.size > RGB) {
        r.size -= RGB;
        if (!unpackRGB(scratch, bytes, p, r.size)) {
          d->rows[row].invalid = true;
          return;
        }
        tile = scratch;
      } else if (r.size < bytes) {
        if (compression_decode_buffer(scratch, bytes + 1, p, r.size, NULL,
                                      COMPRESSION_LZ4_RAW) != bytes) {
          d->rows[row].invalid = true;
          return;
        }
        tile = scratch;
      }
      copyRect(dst, d->pitch, tile, r.w * 4, r.w, r.h);
      p += r.size;
    }
  }
}

bool DSSDecode(const void *packet, size_t count, void *output,
               const void *previous, const uint64_t *stale, uint64_t *changed) {
  return DSSDecodeExtent(packet, count, output, previous, stale, changed, Width, Height, Width * 4);
}

bool DSSDecodeExtent(const void *packet, size_t count, void *output,
                     const void *previous, const uint64_t *stale, uint64_t *changed,
                     int width, int height, int pitch) {
  if (width < 1 || width > 8192 || height < 1 || height > 8192 ||
      width * height > 33554432 || pitch < width * 4 || pitch > 65536)
    return false;
  const int cols = (width + W - 1) / W, rows = (height + H - 1) / H;
  const int idStride = cols < Columns ? Columns : cols;
  if (!packet || !output || !stale || !changed || count < sizeof(Motion) ||
      count > sizeof(Motion) + (size_t)width * height * 4 + cols * rows * sizeof(Record) || output == previous)
    return false;
  Decode d = {.out = output, .previous = previous, .stale = stale,
              .width = width, .height = height, .pitch = pitch, .columns = cols};
  const uint8_t *p = packet, *end = p + count;
  memcpy(&d.shift, p, sizeof(Motion));
  p += sizeof(Motion);
  int last = -1, records = 0;
  // Validate all coordinates and all record boundaries before parallel writes.
  while (p < end) {
    if (end - p < (ptrdiff_t)sizeof(Record))
      return false;
    Record r;
    memcpy(&r, p, sizeof(Record));
    const int row = r.index / idStride, col = r.index % idStride;
    if (r.index <= last || row >= rows || col >= cols || !r.w || !r.h || r.x + r.w > W ||
        r.y + r.h > H)
      return false;
    const int x = col * W + r.x, y = row * H + r.y;
    if (x + r.w > width || y + r.h > height)
      return false;
    if (!previous && (!r.size || r.x || r.y ||
        r.w != (width - x < W ? width - x : W) ||
        r.h != (height - y < H ? height - y : H)))
      return false;
    if (!r.size && (x + d.shift.dx < 0 || y + d.shift.dy < 0 ||
        x + d.shift.dx + r.w > width || y + d.shift.dy + r.h > height))
      return false;
    const int bytes =
        r.size == Solid ? 4 : (r.size > RGB ? r.size - RGB : r.size);
    if (!d.rows[row].start)
      d.rows[row].start = p;
    p += sizeof(Record);
    if (bytes > r.w * r.h * 4 || bytes > end - p)
      return false;
    p += bytes;
    d.rows[row].changes |= 1ULL << col;
    last = r.index;
    ++records;
  }
  if (!previous && records != rows * cols)
    return false;
  // A caret edit often leaves only one row of work. Include stale repairs
  // in the decision: an older output buffer may need many more rows.
  int first = 0;
  while (first < rows && !(d.rows[first].changes | stale[first])) ++first;
  int next = first + 1;
  while (next < rows && !(d.rows[next].changes | stale[next])) ++next;
  if (next < rows)
    dispatch_apply_f(rows, DISPATCH_APPLY_AUTO, &d, decodeRow);
  else if (first < rows)
    decodeRow(&d, first);
  for (int i = 0; i < rows; ++i) {
    if (d.rows[i].invalid)
      return false;
    changed[i] = d.rows[i].changes;
  }
  return true;
}
