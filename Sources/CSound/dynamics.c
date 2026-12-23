#include "internal.h"

// MARK: Loudness (ITU-R BS.1770 K-weighting, re-derived for any sample rate)

void cs_loudness_init(CSLoudness *l, double rate) {
  memset(l, 0, sizeof *l);
  l->rate = rate;
  double k = tan(CS_PI * 1681.974450955533 / rate), q = 0.7071752369554196;
  double vh = pow(10, 3.999843853973347 / 20), vb = pow(vh, 0.4996667741545416), a0 = 1 + k / q + k * k;
  l->shelf = (CSBiquad){ (vh + vb * k / q + k * k) / a0, 2 * (k * k - vh) / a0, (vh - vb * k / q + k * k) / a0,
                         2 * (k * k - 1) / a0, (1 - k / q + k * k) / a0 };
  k = tan(CS_PI * 38.13547087602444 / rate); q = 0.5003270373238773; a0 = 1 + k / q + k * k;
  l->high = (CSBiquad){ 1, -2, 1, 2 * (k * k - 1) / a0, (1 - k / q + k * k) / a0 };
}

void cs_loudness_reset(CSLoudness *l) {
  memset(&l->shelfState, 0, sizeof l->shelfState);
  memset(&l->highState, 0, sizeof l->highState);
  l->momentary = 0;
}

double cs_loudness_add(CSLoudness *l, const CSFrame *buffer, int n) {
  CSFrame sum = cs_frame(0);
  for (int i = 0; i < n; i++) {
    CSFrame y = cs_biquad(&l->high, &l->highState, cs_biquad(&l->shelf, &l->shelfState, buffer[i]));
    sum += y * y;
  }
  double power = (sum.x + sum.y) / n, seconds = n / l->rate;
  l->momentary += (power - l->momentary) * (1 - exp(-seconds / 0.25));
  // Pauses don't count: below -60 LUFS, or 20 dB under what's been playing, the average holds.
  if (l->momentary > 1.17e-6 && l->momentary > l->average * 0.01) {
    l->heard += seconds;
    // A plain average for the first three seconds, then a sliding one.
    l->average += (power - l->average) * fmin(1, fmax(seconds / l->heard, 1 - exp(-seconds / 3)));
  }
  return power;
}

// MARK: Auto level and night mode

void cs_leveler_init(CSLeveler *l, double rate) {
  memset(l, 0, sizeof *l);
  l->rate = rate;
  l->gain = 1;
  cs_loudness_init(&l->meter, rate);
}

void cs_leveler_reset(CSLeveler *l) { cs_loudness_reset(&l->meter); }

static double approach(double value, double target, double up, double down) {
  double change = target - value;
  return value + cs_clamp(change, -down, up);
}

void cs_leveler_process(CSLeveler *l, const CSParams *p, CSFrame *buffer, int n) {
  if (!p->autoLevel && p->night <= 0 && l->levelDB == 0 && l->nightDB == 0) {
    l->gain = 1;
    l->meter.heard = 0;
    l->meter.average = 0;
    return;
  }
  double seconds = n / l->rate;
  double power = cs_loudness_add(&l->meter, buffer, n);

  // Auto level: ride the last few seconds towards the target. Slow up, quicker down.
  double wanted = 0;
  if (p->autoLevel) {
    wanted = l->meter.heard > 0.1 ? cs_clamp(p->autoLevelTarget - cs_lufs(l->meter.average), -15, 12) : l->levelDB;
  }
  l->levelDB = approach(l->levelDB, wanted, 3 * seconds, 9 * seconds);

  // Night mode: everything moves towards one comfortable level, faster than auto level.
  double night = 0;
  l->nightLevel += (power - l->nightLevel) * (1 - exp(-seconds / (power > l->nightLevel ? 0.008 : 0.180)));
  if (p->night > 0) {
    double level = cs_lufs(l->nightLevel) + l->levelDB;
    night = cs_clamp((-23 - level) * 0.72 * p->night, -18, 14);
    if (night > 0) night *= cs_clamp((level + 65) / 15, 0, 1);      // don't lift noise
  }
  double up = 40 * seconds, down = 400 * seconds;
  l->nightDB = approach(l->nightDB, night, up, down);

  double start = l->gain, end = cs_linear(l->levelDB + l->nightDB), step = (end - start) / n;
  for (int i = 0; i < n; i++) {
    start += step;
    buffer[i] *= start;
  }
  l->gain = end;
}

// MARK: Limiter — look-ahead, true-peak aware

void cs_limiter_init(CSLimiter *l, double rate) {
  memset(l, 0, sizeof *l);
  l->ceiling = 0.944;                                   // -0.5 dBTP
  l->half = (int)fmax(8, round(0.00075 * rate));
  l->lookahead = 2 * l->half;                           // 1.5 ms
  l->latency = l->lookahead + 6;
  // Holding the gain for a bass wave's half period keeps it from wobbling along with the waveform,
  // which is what makes simple limiters distort low notes.
  l->window = l->latency + 1 + (int)(0.016 * rate);
  l->release = 1 - exp(-1 / (0.140 * rate));

  int size = cs_next_power(l->latency + 16);
  l->delay = calloc(size, sizeof(CSFrame));
  l->delayMask = size - 1;
  int queue = cs_next_power(l->window + 2);
  l->queueValue = calloc(queue, sizeof(double));
  l->queueTime = calloc(queue, sizeof(int64_t));
  l->queueMask = queue - 1;
  l->boxA = calloc(l->half, sizeof(double));
  l->boxB = calloc(l->half, sizeof(double));

  // Points between samples: 3 at 44.1/48 kHz, 1 at 88.2/96 kHz, none above.
  l->phases = rate < 60000 ? 3 : (rate < 120000 ? 1 : 0);
  for (int phase = 0; phase < l->phases; phase++) {
    double shift = l->phases == 1 ? 0.5 : (phase + 1) / 4.0, sum = 0;
    for (int i = 0; i < 12; i++) {
      double t = i - 5 - shift, w = 0.5 + 0.5 * cos(CS_PI * t / 6.5);
      double tap = (fabs(t) < 1e-9 ? 1 : sin(CS_PI * t) / (CS_PI * t)) * (fabs(t) < 6.5 ? w : 0);
      l->taps[phase][i] = tap;
      sum += tap;
    }
    for (int i = 0; i < 12; i++) l->taps[phase][i] /= sum;
  }
  cs_limiter_reset(l);
}

void cs_limiter_free(CSLimiter *l) {
  free(l->delay); free(l->queueValue); free(l->queueTime); free(l->boxA); free(l->boxB);
}

void cs_limiter_reset(CSLimiter *l) {
  memset(l->delay, 0, (l->delayMask + 1) * sizeof(CSFrame));
  for (int i = 0; i < l->half; i++) l->boxA[i] = l->boxB[i] = 1;
  l->sumA = l->sumB = l->half;
  l->boxIndex = 0;
  l->queueHead = l->queueTail = 0;
  l->envelope = 1;
  l->unity = l->window;
  l->recentPeak = 0;
  l->lowestGain = 1;
}

static double between_samples(const CSLimiter *l) {
  double peak = 0;
  for (int phase = 0; phase < l->phases; phase++) {
    CSFrame sum = cs_frame(0);
    // taps run oldest → newest over the last 12 samples
    for (int i = 0; i < 12; i++) sum += l->taps[phase][i] * l->delay[(l->write - 11 + i) & l->delayMask];
    double value = cs_max2(simd_abs(sum));
    if (value > peak) peak = value;
  }
  return peak;
}

void cs_limiter_process(CSLimiter *l, bool enabled, CSFrame *buffer, int n) {
  double blockPeak = 0;
  for (int i = 0; i < n; i++) blockPeak = fmax(blockPeak, cs_max2(simd_abs(buffer[i])));
  // Between-sample peaks can only matter when the samples themselves come close.
  bool interpolate = enabled && l->phases > 0 && fmax(blockPeak, l->recentPeak) > 0.55 * l->ceiling;
  l->recentPeak = blockPeak;
  bool quiet = !enabled || (blockPeak <= l->ceiling && !interpolate);
  double lowest = 1;

  for (int i = 0; i < n; i++) {
    CSFrame x = buffer[i];
    l->write = (l->write + 1) & l->delayMask;
    l->delay[l->write] = x;
    l->time++;

    if (quiet && l->unity >= l->window) {               // nothing to do: pure delay
      buffer[i] = l->delay[(l->write - l->latency) & l->delayMask];
      continue;
    }

    double wanted = 1;
    if (enabled) {
      double peak = cs_max2(simd_abs(x));
      if (interpolate) peak = fmax(peak, between_samples(l));
      if (peak > l->ceiling) wanted = l->ceiling / peak;
    }
    // Lowest wanted gain in the window (monotonic queue; long quiet stretches never enter it).
    while (l->queueTail > l->queueHead && l->queueTime[l->queueHead & l->queueMask] <= l->time - l->window) l->queueHead++;
    if (wanted < 1) {
      while (l->queueTail > l->queueHead && l->queueValue[(l->queueTail - 1) & l->queueMask] >= wanted) l->queueTail--;
      l->queueValue[l->queueTail & l->queueMask] = wanted;
      l->queueTime[l->queueTail & l->queueMask] = l->time;
      l->queueTail++;
      l->unity = 0;
    }
    double target = l->queueTail > l->queueHead ? l->queueValue[l->queueHead & l->queueMask] : 1;
    if (target < l->envelope) l->envelope = target;
    else {
      l->envelope += (target - l->envelope) * l->release;
      if (target - l->envelope < 1e-6) l->envelope = target;
    }
    // Two moving averages turn the step down into a smooth curve that lands before the peak does.
    l->sumA += l->envelope - l->boxA[l->boxIndex];
    l->boxA[l->boxIndex] = l->envelope;
    double averaged = l->sumA / l->half;
    l->sumB += averaged - l->boxB[l->boxIndex];
    l->boxB[l->boxIndex] = averaged;
    double gain = l->sumB / l->half;
    if (++l->boxIndex == l->half) l->boxIndex = 0;

    if (l->envelope == 1) {
      if (++l->unity >= l->window) {
        for (int k = 0; k < l->half; k++) l->boxA[k] = l->boxB[k] = 1;
        l->sumA = l->sumB = l->half;
        gain = 1;
      }
    } else l->unity = 0;
    if (gain < lowest) lowest = gain;
    CSFrame y = l->delay[(l->write - l->latency) & l->delayMask] * gain;
    // The gain already keeps peaks below the ceiling; this only matters for signals so absurd that rounding fails.
    buffer[i] = enabled ? simd_clamp(y, cs_frame(-l->ceiling), cs_frame(l->ceiling)) : y;
  }
  l->lowestGain = lowest;
}
