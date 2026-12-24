#include <stdint.h>
#include <stddef.h>
// Scratch has width * height * channels floats. Guide is full-resolution Y.
void SSRestoreShadows(const uint8_t *src, size_t srcStride, uint8_t *dst,
    size_t dstStride, int width, int height, int channels, const uint8_t *guide,
    size_t guideStride, float *scratch, const float *rangeWeights,
    const float *toneCurve, float strength);
