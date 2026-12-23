#ifndef EQBAR_CSOUND_INTERNAL_H
#define EQBAR_CSOUND_INTERNAL_H

#include "CSound.h"
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define CS_PI 3.14159265358979323846

static inline CSFrame cs_frame(double v) { return simd_make_double2(v, v); }
static inline double cs_max2(CSFrame v) { return v.x > v.y ? v.x : v.y; }
static inline double cs_clamp(double v, double lo, double hi) { return v < lo ? lo : (v > hi ? hi : v); }
static inline double cs_db(double linear) { return 20 * log10(linear > 1e-9 ? linear : 1e-9); }
static inline double cs_linear(double db) { return pow(10, db / 20); }
static inline int cs_min(int a, int b) { return a < b ? a : b; }
static inline int cs_next_power(int n) { int p = 1; while (p < n) p <<= 1; return p; }

// MARK: Glide — a value that moves to its target over ~20 ms instead of jumping.

typedef struct { double value, target; } CSGlide;

/// Per-sample step for the next `n` samples; the caller adds it n times.
static inline double cs_glide(CSGlide *g, double target, double samplesPerTau, int n, double *start) {
  g->target = target;
  if (!isfinite(g->value)) g->value = target;        // never stay stuck on a bad number
  *start = g->value;
  if (g->value == target) return 0;
  double end = target + (g->value - target) * exp(-n / samplesPerTau);
  if (fabs(end - target) < 1e-6 * (1 + fabs(target))) end = target;
  g->value = end;
  return (end - *start) / n;
}

// MARK: Plain biquad for fixed filters

typedef struct { double b0, b1, b2, a1, a2; } CSBiquad;
typedef struct { CSFrame z1, z2; } CSBiquadState;

static inline CSFrame cs_biquad(const CSBiquad *c, CSBiquadState *s, CSFrame x) {
  CSFrame y = c->b0 * x + s->z1;
  s->z1 = c->b1 * x - c->a1 * y + s->z2;
  s->z2 = c->b2 * x - c->a2 * y;
  return y;
}

CSBiquad cs_design_lowpass(double frequency, double q, double rate);
CSBiquad cs_design_highpass(double frequency, double q, double rate);

// MARK: Cascade — filters whose coefficients glide when they change

typedef struct {
  int active, capacity, rampLeft;
  CSSection *current, *step, *target;
  CSBiquadState *state;
} CSCascade;

void cs_cascade_init(CSCascade *c, int capacity);
void cs_cascade_free(CSCascade *c);
void cs_cascade_reset(CSCascade *c);
void cs_cascade_set(CSCascade *c, const CSSection *target, int count, int rampFrames);
void cs_cascade_process(CSCascade *c, CSFrame *buffer, int frames);
static inline bool cs_cascade_idle(const CSCascade *c) { return c->active == 0; }

// MARK: Effects

typedef struct {
  double tau;                                   // samples for ~20 ms glides
  CSGlide warmth, clarity, tube;
  CSBiquad warmSplit, warmSmooth, clarityHigh, tubeLow1, tubeLow2;
  CSBiquadState warmA, warmB, warmOut, clarityState, tube1, tube2;
  CSFrame warmDC, warmDCInput, tubeDC, tubeDCInput;
  double warmDCPole, tubeDCPole;
  double fast, slow, punch, fastUp, fastDown, slowUp, slowDown, punchSmooth;
} CSEffects;

void cs_effects_init(CSEffects *e, double rate);
void cs_effects_reset(CSEffects *e);
void cs_effects_process(CSEffects *e, const CSParams *p, CSFrame *buffer, int frames);

typedef struct {
  double tau;
  CSCascade voice;
  CSGlide width, crossfeed;
  double *delay;
  int delayMask, delayWrite, delayWhole;
  double delayFraction, lowCoefficient, low, widthLow, widthCoefficient;
} CSStage;

void cs_stage_init(CSStage *s, double rate);
void cs_stage_free(CSStage *s);
void cs_stage_reset(CSStage *s);
void cs_stage_process(CSStage *s, const CSParams *p, CSFrame *buffer, int frames);

// MARK: Dynamics

/// K-weighted loudness (ITU-R BS.1770) over the last few seconds.
typedef struct {
  double rate, momentary, average, heard;       // power, power, seconds of audible input so far
  CSBiquad shelf, high;
  CSBiquadState shelfState, highState;
} CSLoudness;

void cs_loudness_init(CSLoudness *l, double rate);
void cs_loudness_reset(CSLoudness *l);
/// Feeds one block; returns its own (unsmoothed) mean power.
double cs_loudness_add(CSLoudness *l, const CSFrame *buffer, int frames);
static inline double cs_lufs(double power) { return -0.691 + 10 * log10(power > 1e-12 ? power : 1e-12); }

typedef struct {
  double rate;
  CSLoudness meter;
  double levelDB, nightDB, nightLevel, gain;
} CSLeveler;

void cs_leveler_init(CSLeveler *l, double rate);
void cs_leveler_reset(CSLeveler *l);
void cs_leveler_process(CSLeveler *l, const CSParams *p, CSFrame *buffer, int frames);

typedef struct {
  double ceiling, release;
  int lookahead, half, latency, window;
  CSFrame *delay; int delayMask, write;
  // Sliding minimum of the wanted gain.
  double *queueValue; int64_t *queueTime; int queueMask; int64_t queueHead, queueTail, time;
  double envelope;
  double *boxA, *boxB; int boxIndex; double sumA, sumB; int unity;
  // True-peak interpolation.
  int phases; double taps[3][12]; double recentPeak, hopPeak;
  double lowestGain;
} CSLimiter;

void cs_limiter_init(CSLimiter *l, double rate);
void cs_limiter_free(CSLimiter *l);
void cs_limiter_reset(CSLimiter *l);
void cs_limiter_process(CSLimiter *l, bool enabled, CSFrame *buffer, int frames);

// MARK: Room

typedef struct CSRoom CSRoom;
CSRoom *cs_room_create(double rate);
void cs_room_free(CSRoom *room);
void cs_room_reset(CSRoom *room);
/// Adds the room to `buffer`. Returns without touching the audio when it's off and has faded out.
void cs_room_process(CSRoom *room, const CSParams *p, CSFrame *buffer, int frames);

#endif
