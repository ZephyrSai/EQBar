#include "internal.h"

// MARK: Warmth, clarity, tube

void cs_effects_init(CSEffects *e, double rate) {
  memset(e, 0, sizeof *e);
  e->tau = 0.012 * rate;
  e->warmSplit = cs_design_lowpass(110, 0.7071, rate);
  e->warmSmooth = cs_design_lowpass(420, 0.7071, rate);
  e->warmDCPole = exp(-2 * CS_PI * 18 / rate);
  e->clarityHigh = cs_design_highpass(3800, 0.7071, rate);
  // Squaring doubles frequencies and cubing triples them, so feeding the shaper only what's below
  // 7 kHz keeps every new harmonic inside the band: no aliasing, no oversampling needed.
  e->tubeLow1 = cs_design_lowpass(6500, 0.5412, rate);
  e->tubeLow2 = cs_design_lowpass(6500, 1.3066, rate);
  e->tubeDCPole = exp(-2 * CS_PI * 12 / rate);
  e->fastUp = 1 - exp(-1 / (0.0008 * rate));
  e->fastDown = 1 - exp(-1 / (0.020 * rate));
  e->slowUp = 1 - exp(-1 / (0.030 * rate));
  e->slowDown = 1 - exp(-1 / (0.090 * rate));
  e->punchSmooth = 1 - exp(-1 / (0.0015 * rate));
}

void cs_effects_reset(CSEffects *e) {
  CSBiquadState zero = { cs_frame(0), cs_frame(0) };
  e->warmA = e->warmB = e->warmOut = e->clarityState = e->tube1 = e->tube2 = zero;
  e->warmDC = e->warmDCInput = e->tubeDC = e->tubeDCInput = cs_frame(0);
  e->fast = e->slow = e->punch = 0;
}

/// Bass harmonics: a soft saturator on everything below ~110 Hz. Only what the saturator changes is
/// added, so quiet bass stays untouched and small drivers still suggest the low notes.
static void warmth(CSEffects *e, double target, CSFrame *buffer, int n) {
  double amount, step = cs_glide(&e->warmth, target, e->tau, n, &amount);
  for (int i = 0; i < n; i++) {
    amount += step;
    CSFrame low = cs_biquad(&e->warmSplit, &e->warmB, cs_biquad(&e->warmSplit, &e->warmA, buffer[i]));
    double drive = 1 + 1.35 * amount;
    CSFrame driven = drive * low;
    CSFrame odd = driven * simd_rsqrt(1 + driven * driven) / drive - low;
    CSFrame even = 0.36 * driven * driven / (1 + driven * driven);
    CSFrame dc = even - e->warmDCInput + e->warmDCPole * e->warmDC;
    e->warmDCInput = even;
    e->warmDC = dc;
    CSFrame added = cs_biquad(&e->warmSmooth, &e->warmOut, 1.1 * odd + dc);
    buffer[i] += amount * added;
  }
}

/// Clarity: a gentle lift above ~4 kHz that opens further on attacks. Linear apart from the slow
/// gain, so it adds detail rather than distortion.
static void clarity(CSEffects *e, double target, CSFrame *buffer, int n) {
  double amount, step = cs_glide(&e->clarity, target, e->tau, n, &amount);
  for (int i = 0; i < n; i++) {
    amount += step;
    CSFrame high = cs_biquad(&e->clarityHigh, &e->clarityState, buffer[i]);
    double level = cs_max2(simd_abs(high));
    e->fast += (level - e->fast) * (level > e->fast ? e->fastUp : e->fastDown);
    e->slow += (level - e->slow) * (level > e->slow ? e->slowUp : e->slowDown);
    double attack = cs_clamp((e->fast - 1.5 * e->slow) / (e->slow + 1e-5), 0, 1);
    e->punch += (attack - e->punch) * e->punchSmooth;
    buffer[i] += amount * (0.32 + 0.30 * e->punch) * high;
  }
}

/// Tube: mostly second harmonic with a little third, like a triode stage.
static void tube(CSEffects *e, double target, CSFrame *buffer, int n) {
  double amount, step = cs_glide(&e->tube, target, e->tau, n, &amount);
  for (int i = 0; i < n; i++) {
    amount += step;
    CSFrame x = cs_biquad(&e->tubeLow2, &e->tube2, cs_biquad(&e->tubeLow1, &e->tube1, buffer[i]));
    x = simd_clamp(x, -1.5, 1.5);
    CSFrame square = x * x;
    CSFrame dc = square - e->tubeDCInput + e->tubeDCPole * e->tubeDC;
    e->tubeDCInput = square;
    e->tubeDC = dc;
    buffer[i] += amount * (0.07 * dc - 0.035 * square * x);
  }
}

void cs_effects_process(CSEffects *e, const CSParams *p, CSFrame *buffer, int n) {
  if (p->warmth > 0 || e->warmth.value > 0) warmth(e, p->warmth, buffer, n);
  if (p->clarity > 0 || e->clarity.value > 0) clarity(e, p->clarity, buffer, n);
  if (p->tube > 0 || e->tube.value > 0) tube(e, p->tube, buffer, n);
}

// MARK: Stage — voice, width and crossfeed, in mid/side so centred sound is never coloured

void cs_stage_init(CSStage *s, double rate) {
  memset(s, 0, sizeof *s);
  s->tau = 0.012 * rate;
  cs_cascade_init(&s->voice, CS_BANK_SECTIONS);
  s->width.value = s->width.target = 1;
  // The far ear hears a sound about 0.28 ms later and without its highs.
  double samples = 0.00028 * rate;
  s->delayFraction = samples - (int)samples;
  s->delayWhole = (int)samples - 1;                // the loop itself adds one sample
  int size = cs_next_power(s->delayWhole + 4);
  s->delay = calloc(size, sizeof(double));
  s->delayMask = size - 1;
  s->lowCoefficient = 1 - exp(-2 * CS_PI * 720 / rate);
  s->widthCoefficient = 1 - exp(-2 * CS_PI * 220 / rate);
}

void cs_stage_free(CSStage *s) {
  cs_cascade_free(&s->voice);
  free(s->delay);
}

void cs_stage_reset(CSStage *s) {
  cs_cascade_reset(&s->voice);
  memset(s->delay, 0, (s->delayMask + 1) * sizeof(double));
  s->low = s->widthLow = 0;
}

void cs_stage_process(CSStage *s, const CSParams *p, CSFrame *buffer, int n) {
  bool widthActive = p->width != 1 || s->width.value != 1;
  bool crossfeedActive = p->crossfeed > 0 || s->crossfeed.value > 0;
  if (!widthActive && !crossfeedActive && cs_cascade_idle(&s->voice)) return;

  for (int i = 0; i < n; i++) {
    CSFrame v = buffer[i];
    buffer[i] = simd_make_double2(0.5 * (v.x + v.y), 0.5 * (v.x - v.y));
  }
  cs_cascade_process(&s->voice, buffer, n);

  if (widthActive) {
    double width, step = cs_glide(&s->width, p->width, s->tau, n, &width);
    for (int i = 0; i < n; i++) {
      width += step;
      double side = buffer[i].y;
      s->widthLow += (side - s->widthLow) * s->widthCoefficient;
      // Widening skips the bass, which would only get boomy; narrowing takes everything.
      buffer[i].y = width > 1 ? side + (width - 1) * (side - s->widthLow) : side * width;
    }
  }

  // Crossfeed sends a delayed, low-passed copy (H) of each channel to the other ear. Done directly
  // that also colours the centre by 1 + fH; dividing it back out leaves the centre exactly as it was
  // and turns the side signal into S(1 - fH) / (1 + fH), which is the feedback loop below.
  if (crossfeedActive) {
    double feed, step = cs_glide(&s->crossfeed, 0.55 * p->crossfeed, s->tau, n, &feed);
    for (int i = 0; i < n; i++) {
      feed += step;
      int at = s->delayWrite - s->delayWhole;
      double delayed = s->delay[at & s->delayMask] * (1 - s->delayFraction)
                     + s->delay[(at - 1) & s->delayMask] * s->delayFraction;
      s->low += (delayed - s->low) * s->lowCoefficient;
      double side = buffer[i].y, out = side - feed * s->low;
      s->delayWrite = (s->delayWrite + 1) & s->delayMask;
      s->delay[s->delayWrite] = side + out;
      buffer[i].y = out;
    }
  }

  for (int i = 0; i < n; i++) {
    CSFrame v = buffer[i];
    buffer[i] = simd_make_double2(v.x + v.y, v.x - v.y);
  }
}
