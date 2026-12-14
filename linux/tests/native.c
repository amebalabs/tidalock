// Emit three length-prefixed packets for the Rust c_encoder_fixture test.
#include "Tiles.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
int main(void) {
  DSSTiles *t = DSSCreateTiles();
  assert(t);
  uint64_t dirty[45];
  memset(dirty, 255, sizeof dirty);
  size_t w = 2940, h = 1912, pitch = w * 4 + 32;
  assert(DSSSetExtent(t, w, h));
  unsigned char *image = calloc(h, pitch), *ref = calloc(h, pitch);
  for (size_t y = 0; y < h; y++)
    for (size_t x = 0; x < w; x++) {
      unsigned char *p = image + y * pitch + x * 4;
      p[0] = x;
      p[1] = y;
      p[2] = x + y;
      p[3] = 255;
    }
  const void *out;
  for (int i = 0; i < 3; i++) {
    if (i == 1) {
      memcpy(ref, image, h * pitch);
      image[(h - 1) * pitch + (w - 1) * 4] = 99;
    }
    if (i == 2)
      memcpy(ref, image, h * pitch);
    size_t n = DSSEncode(t, (DSSImage){image, pitch},
                         (DSSImage){i ? ref : NULL, pitch}, dirty, &out);
    assert(n && (i != 2 || n == 4));
    fwrite(&n, 8, 1, stdout);
    fwrite(out, 1, n, stdout);
  }
  DSSFreeTiles(t);
  free(image);
  free(ref);
}
