#include "internal.h"
#include <Accelerate/Accelerate.h>

// Uniformly partitioned overlap-save convolution. The partition grows with the sample rate, so an
// impulse response costs about the same share of a core at any rate.

struct CSConvolver {
  int size, half, log2n, partitions, paths;    // size = 2 × half; half = partition length
  FFTSetup setup;
  float *spectra[4];                           // per path: partitions × size (real | imag)
  float *history[2];                           // per input: partitions × size
  int newest;
  float *input[2], *output[2];                 // previous + current block; finished block
  int fill;
  float *work, *sum;
};

static void forward(CSConvolver *c, const float *time, float *spectrum) {
  DSPSplitComplex split = { spectrum, spectrum + c->half };
  vDSP_ctoz((const DSPComplex *)time, 2, &split, 1, c->half);
  vDSP_fft_zrip(c->setup, &split, 1, c->log2n, kFFTDirection_Forward);
}

CSConvolver *cs_convolver_create(const float *const *impulse, int channels, int length, double rate) {
  if (length < 1 || (channels != 1 && channels != 2 && channels != 4)) return NULL;
  CSConvolver *c = calloc(1, sizeof *c);
  c->half = 512;
  while (c->half < 512 * rate / 50000) c->half *= 2;
  c->size = 2 * c->half;
  c->log2n = (int)round(log2(c->size));
  c->partitions = (length + c->half - 1) / c->half;
  c->paths = channels == 4 ? 4 : 2;
  c->setup = vDSP_create_fftsetup(c->log2n, kFFTRadix2);
  c->work = calloc(c->size, sizeof(float));
  c->sum = calloc(c->size, sizeof(float));
  for (int i = 0; i < 2; i++) {
    c->history[i] = calloc((size_t)c->partitions * c->size, sizeof(float));
    c->input[i] = calloc(c->size, sizeof(float));
    c->output[i] = calloc(c->half, sizeof(float));
  }
  float scale = 1.0f / (4 * c->size);           // zrip's forward passes each add ×2, the inverse × size
  for (int path = 0; path < c->paths; path++) {
    const float *source = impulse[channels == 1 ? 0 : path];
    c->spectra[path] = calloc((size_t)c->partitions * c->size, sizeof(float));
    for (int k = 0; k < c->partitions; k++) {
      memset(c->work, 0, c->size * sizeof(float));
      int count = cs_min(c->half, length - k * c->half);
      vDSP_vsmul(source + k * c->half, 1, &scale, c->work, 1, count);
      forward(c, c->work, c->spectra[path] + (size_t)k * c->size);
    }
  }
  return c;
}

void cs_convolver_free(CSConvolver *c) {
  if (!c) return;
  vDSP_destroy_fftsetup(c->setup);
  for (int i = 0; i < 4; i++) free(c->spectra[i]);
  for (int i = 0; i < 2; i++) { free(c->history[i]); free(c->input[i]); free(c->output[i]); }
  free(c->work); free(c->sum); free(c);
}

int cs_convolver_latency(const CSConvolver *c) { return c->half; }

void cs_convolver_reset(CSConvolver *c) {
  for (int i = 0; i < 2; i++) {
    memset(c->history[i], 0, (size_t)c->partitions * c->size * sizeof(float));
    memset(c->input[i], 0, c->size * sizeof(float));
    memset(c->output[i], 0, c->half * sizeof(float));
  }
  c->fill = 0;
}

static void run_block(CSConvolver *c) {
  if (--c->newest < 0) c->newest = c->partitions - 1;
  // `newest` counts down, so partition k's history sits at newest + k.
  for (int i = 0; i < 2; i++) forward(c, c->input[i], c->history[i] + (size_t)c->newest * c->size);
  for (int ear = 0; ear < 2; ear++) {
    memset(c->sum, 0, c->size * sizeof(float));
    DSPSplitComplex sum = { c->sum, c->sum + c->half };
    float dc = 0, nyquist = 0;
    int routes = c->paths == 4 ? 2 : 1;
    for (int route = 0; route < routes; route++) {
      int input = c->paths == 4 ? route : ear, path = c->paths == 4 ? route * 2 + ear : ear;
      for (int k = 0; k < c->partitions; k++) {
        int slot = c->newest + k;
        if (slot >= c->partitions) slot -= c->partitions;
        float *x = c->history[input] + (size_t)slot * c->size, *h = c->spectra[path] + (size_t)k * c->size;
        DSPSplitComplex a = { x, x + c->half }, b = { h, h + c->half };
        dc += x[0] * h[0];
        nyquist += x[c->half] * h[c->half];
        vDSP_zvma(&a, 1, &b, 1, &sum, 1, &sum, 1, c->half);
      }
    }
    c->sum[0] = dc;
    c->sum[c->half] = nyquist;
    vDSP_fft_zrip(c->setup, &sum, 1, c->log2n, kFFTDirection_Inverse);
    vDSP_ztoc(&sum, 1, (DSPComplex *)c->work, 2, c->half);
    memcpy(c->output[ear], c->work + c->half, c->half * sizeof(float));
  }
  for (int i = 0; i < 2; i++) memcpy(c->input[i], c->input[i] + c->half, c->half * sizeof(float));
}

void cs_convolver_process(CSConvolver *c, CSFrame *buffer, int frames) {
  for (int i = 0; i < frames; i++) {
    c->input[0][c->half + c->fill] = (float)buffer[i].x;
    c->input[1][c->half + c->fill] = (float)buffer[i].y;
    buffer[i] = simd_make_double2(c->output[0][c->fill], c->output[1][c->fill]);
    if (++c->fill == c->half) {
      c->fill = 0;
      run_block(c);
    }
  }
}
