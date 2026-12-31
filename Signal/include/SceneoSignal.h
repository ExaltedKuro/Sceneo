#ifndef SCENEO_SIGNAL_H
#define SCENEO_SIGNAL_H
#include <stdint.h>
#include <stddef.h>

// Contiguous 8-bit grayscale frames. Return -1 for malformed or blank windows.
// Modes: 0 balanced, 1 motion, 2 detail. The score is in [0, 1].
double sceneo_score(const uint8_t *pixels, size_t count, int width, int height, int mode);
#endif
