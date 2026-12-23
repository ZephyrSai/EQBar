#include "internal.h"

// The room: sixteen delay lines feeding each other through a Hadamard matrix, with the sound smeared
// by a few all-pass filters first so the tail is dense from the start. The original stereo signal is
// never replaced; the room is added to it.

enum { LINES = 16, LINE_SIZE = 16384, PRE_SIZE = 16384, DIFFUSER_SIZE = 2048, EARLY = 12 };

double cs_room_rate(double rate) {
  while (rate > 100000) rate /= 2;
  return rate;
}

static bool is_prime(int n) {
  if (n < 4) return n > 1;
  if (n % 2 == 0) return false;
  for (int i = 3; i * i <= n; i += 2) if (n % i == 0) return false;
  return true;
}

static int next_prime(int n) { while (!is_prime(n)) n++; return n; }

CSRoomConfig cs_room_design(double sampleRate, CSRoomShape shape) {
  double rate = cs_room_rate(sampleRate);
  CSRoomConfig c;
  memset(&c, 0, sizeof c);
  double w = 2 * CS_PI * cs_clamp(shape.damping, 800, rate * 0.45) / rate, cw = cos(w);

  for (int i = 0; i < LINES; i++) {
    // Spread evenly on a log scale from 0.55× to 1.6× the room size, then nudged to primes so no
    // two lines ever line up into a pitch.
    double seconds = shape.size * 0.55 * pow(1.6 / 0.55, (i + 0.35 * sin(i * 2.4)) / (LINES - 1));
    int length = next_prime((int)cs_clamp(seconds * rate, 200, LINE_SIZE - 64));
    for (int k = 0; k < i; k++) if (c.length[k] == length) { length = next_prime(length + 1); k = -1; }
    c.length[i] = length;
    double gain = pow(10, -3 * length / (rate * shape.rt60));
    c.gain[i] = (float)gain;
    // One-pole low-pass in the loop, set so the tail dies twice as fast at the damping frequency.
    double h = gain * gain, a = 1 - h * cw, b = 1 - h;   // h = extra loss at that frequency, squared
    c.pole[i] = (float)(b > 1e-9 ? (a - sqrt(fmax(0, a * a - b * b))) / b : 0);
  }
  // Long, bright rooms store more energy. Average it over the band so the wet level follows the mix
  // slider and not the choice of room.
  double stored = 0;
  for (int k = 0; k < 8; k++) {
    double cosine = cos(2 * CS_PI * 150 * pow(2, k * 0.8) / rate), kept = 0;
    for (int i = 0; i < LINES; i++) {
      double q = c.pole[i], low = (1 - q) * (1 - q) / (1 - 2 * q * cosine + q * q);
      kept += c.gain[i] * c.gain[i] * low / LINES;
    }
    stored += 1 / (1 - kept) / 8;
  }
  c.tailLevel = (float)(2 * sqrt((1 - shape.early) / stored));

  static const double diffuser[2][4] = { { 0.0043, 0.0067, 0.0103, 0.0149 }, { 0.0047, 0.0071, 0.0097, 0.0157 } };
  double stretch = cs_clamp(shape.size / 0.045, 0.45, 1.6);
  for (int side = 0; side < 2; side++) {
    for (int i = 0; i < 4; i++) {
      c.diffuser[side][i] = next_prime((int)cs_clamp(diffuser[side][i] * stretch * rate, 20, DIFFUSER_SIZE - 8));
    }
  }
  c.diffusion = (float)cs_clamp(shape.diffusion, 0, 0.75);

  // First reflections: walls at growing distances, a little different for each ear.
  static const double pattern[2][EARLY] = {
    { 0.07, 0.13, 0.21, 0.27, 0.36, 0.43, 0.52, 0.59, 0.69, 0.78, 0.88, 0.99 },
    { 0.05, 0.15, 0.19, 0.30, 0.34, 0.46, 0.49, 0.62, 0.67, 0.81, 0.86, 1.02 } };
  double span = shape.size * 1.7, energy[2] = { 0, 0 };
  for (int side = 0; side < 2; side++) {
    for (int i = 0; i < EARLY; i++) {
      c.earlyTime[side][i] = (int)cs_clamp(pattern[side][i] * span * rate, 1, PRE_SIZE / 2 - 1);
      double g = pow(10, -1.1 * pattern[side][i]) * ((i * 7 + side * 3) % 5 < 2 ? -1 : 1);
      c.earlyGain[side][i] = (float)g;
      energy[side] += g * g;
    }
    for (int i = 0; i < EARLY; i++) c.earlyGain[side][i] *= (float)sqrt(shape.early / energy[side]);
  }
  c.preDelay = (int)cs_clamp(shape.preDelay * rate, 0, PRE_SIZE / 2 - 1);
  c.inputPole = (float)exp(-2 * CS_PI * 12500 / rate);
  return c;
}

struct CSRoom {
  double rate, roomRate, tau;
  int factor;                        // device rate ÷ room rate
  // Rate conversion for the wet path only.
  int taps, historyMask, historyWrite, phase;
  float *filter;                     // factor × 12 taps
  simd_float2 *history;              // device-rate input
  simd_float2 wetHistory[16]; int wetWrite;

  CSRoomConfig config;
  bool configured, used;
  double fade;                       // wet fade while switching rooms, 0–1
  CSGlide dry, wet;

  simd_float16 *lines; int write;
  simd_float2 *pre; int preWrite;
  simd_float2 *diffusers[4]; int diffuserWrite;
  simd_float16 low;
  simd_float2 inputLow;
  CSBiquad high; CSBiquadState highState;
  double lfoCos, lfoSin, lfoStepCos, lfoStepSin; float lfoDepth;
};

CSRoom *cs_room_create(double rate) {
  CSRoom *r = calloc(1, sizeof *r);
  r->rate = rate;
  r->roomRate = cs_room_rate(rate);
  r->factor = (int)round(rate / r->roomRate);
  r->tau = 0.020 * rate;
  r->dry.value = r->dry.target = 1;
  if (posix_memalign((void **)&r->lines, 64, LINE_SIZE * sizeof(simd_float16)) != 0) abort();
  memset(r->lines, 0, LINE_SIZE * sizeof(simd_float16));
  r->pre = calloc(PRE_SIZE, sizeof(simd_float2));
  for (int i = 0; i < 4; i++) r->diffusers[i] = calloc(DIFFUSER_SIZE, sizeof(simd_float2));
  r->high = cs_design_highpass(95, 0.6, r->roomRate);
  double w = 2 * CS_PI * 0.63 / r->roomRate;
  r->lfoCos = 1;
  r->lfoStepCos = cos(w);
  r->lfoStepSin = sin(w);
  r->lfoDepth = (float)(0.00011 * r->roomRate);

  r->taps = r->factor * 12;
  int size = cs_next_power(r->taps + 1);
  r->history = calloc(size, sizeof(simd_float2));
  r->historyMask = size - 1;
  r->filter = calloc(r->taps, sizeof(float));
  double sum = 0, cutoff = 0.27 / r->factor;            // cycles per device sample
  for (int i = 0; i < r->taps; i++) {
    double t = i - (r->taps - 1) / 2.0, x = 2 * CS_PI * cutoff * t;
    double window = 0.42 + 0.5 * cos(2 * CS_PI * t / r->taps) + 0.08 * cos(4 * CS_PI * t / r->taps);
    double tap = (fabs(x) < 1e-9 ? 1 : sin(x) / x) * window;
    r->filter[i] = (float)tap;
    sum += tap;
  }
  for (int i = 0; i < r->taps; i++) r->filter[i] /= (float)sum;
  return r;
}

void cs_room_free(CSRoom *r) {
  if (!r) return;
  free(r->lines); free(r->pre); free(r->history); free(r->filter);
  for (int i = 0; i < 4; i++) free(r->diffusers[i]);
  free(r);
}

void cs_room_reset(CSRoom *r) {
  if (!r->used) return;
  r->used = false;
  memset(r->lines, 0, LINE_SIZE * sizeof(simd_float16));
  memset(r->pre, 0, PRE_SIZE * sizeof(simd_float2));
  for (int i = 0; i < 4; i++) memset(r->diffusers[i], 0, DIFFUSER_SIZE * sizeof(simd_float2));
  memset(r->history, 0, (r->historyMask + 1) * sizeof(simd_float2));
  memset(r->wetHistory, 0, sizeof r->wetHistory);
  memset(&r->highState, 0, sizeof r->highState);
  r->low = (simd_float16)0;
  r->inputLow = simd_make_float2(0, 0);
}

/// 16-point Hadamard transform, scaled to keep energy constant.
static inline simd_float16 hadamard(simd_float16 v) {
  simd_float8 a = v.lo + v.hi, b = v.lo - v.hi;
  simd_float4 c = a.lo + a.hi, d = a.lo - a.hi, e = b.lo + b.hi, f = b.lo - b.hi;
#define PAIR(q) ({ simd_float4 s = simd_make_float4((q).lo + (q).hi, (q).lo - (q).hi); \
                   simd_make_float4(s.x + s.y, s.x - s.y, s.z + s.w, s.z - s.w); })
  simd_float16 out = simd_make_float16(simd_make_float8(PAIR(c), PAIR(d)), simd_make_float8(PAIR(e), PAIR(f)));
#undef PAIR
  return out * 0.25f;
}

static inline simd_float2 room_tick(CSRoom *r, const CSRoomConfig *c, simd_float16 gain, simd_float16 pole, simd_float2 x) {
  // Air takes the very top; then the gap before the first reflection.
  r->inputLow = x + c->inputPole * (r->inputLow - x);
  r->preWrite = (r->preWrite + 1) & (PRE_SIZE - 1);

  // Diffusers.
  simd_float2 v = r->inputLow;
  r->diffuserWrite = (r->diffuserWrite + 1) & (DIFFUSER_SIZE - 1);
  for (int i = 0; i < 4; i++) {
    simd_float2 *line = r->diffusers[i];
    simd_float2 old = simd_make_float2(line[(r->diffuserWrite - c->diffuser[0][i]) & (DIFFUSER_SIZE - 1)].x,
                                       line[(r->diffuserWrite - c->diffuser[1][i]) & (DIFFUSER_SIZE - 1)].y);
    simd_float2 in = v - c->diffusion * old;
    line[r->diffuserWrite] = in;
    v = old + c->diffusion * in;
  }
  r->pre[r->preWrite] = v;

  // First reflections.
  int start = r->preWrite - c->preDelay;
  simd_float2 early = simd_make_float2(0, 0);
  for (int i = 0; i < EARLY; i++) {
    early.x += c->earlyGain[0][i] * r->pre[(start - c->earlyTime[0][i]) & (PRE_SIZE - 1)].x;
    early.y += c->earlyGain[1][i] * r->pre[(start - c->earlyTime[1][i]) & (PRE_SIZE - 1)].y;
  }

  // Tail.
  simd_float16 out;
  const float *memory = (const float *)r->lines;
  for (int i = 0; i < LINES; i++) out[i] = memory[((r->write - c->length[i]) & (LINE_SIZE - 1)) * LINES + i];
  // Four of the lines drift by a few samples, which breaks up any ringing that's left.
  double cosine = r->lfoCos * r->lfoStepCos - r->lfoSin * r->lfoStepSin;
  r->lfoSin = r->lfoCos * r->lfoStepSin + r->lfoSin * r->lfoStepCos;
  r->lfoCos = cosine;
  const float wave[4] = { (float)r->lfoCos, (float)r->lfoSin, -(float)r->lfoCos, -(float)r->lfoSin };
  for (int k = 0; k < 4; k++) {
    int i = k * 4 + 1;
    float shift = r->lfoDepth * (1 + wave[k]), whole = floorf(shift), part = shift - whole;
    int at = r->write - c->length[i] + (int)whole;
    float near = memory[((at + 1) & (LINE_SIZE - 1)) * LINES + i], far = memory[(at & (LINE_SIZE - 1)) * LINES + i];
    out[i] = far + part * (near - far);
  }
  r->low = out + pole * (r->low - out);
  simd_float16 lost = r->low * gain;

  simd_float2 feed = r->pre[start & (PRE_SIZE - 1)];
  simd_float4 l = feed.x, right = feed.y;
  const simd_float4 signs = { 1, -1, 1, -1 };
  simd_float16 inject = simd_make_float16(simd_make_float8(l, right * signs), simd_make_float8(l * signs, right));
  r->lines[r->write] = hadamard(lost) + inject * 0.35355339f;   // 8 lines per channel, unit energy
  r->write = (r->write + 1) & (LINE_SIZE - 1);

  const simd_float4 sa = { 1, 1, -1, -1 }, sb = { 1, -1, -1, 1 };
  float left = simd_reduce_add(out.lo.lo * sa) + simd_reduce_add(out.lo.hi * sb)
             + simd_reduce_add(out.hi.lo) + simd_reduce_add(out.hi.hi * signs);
  float rightOut = simd_reduce_add(out.lo.lo * sb) - simd_reduce_add(out.lo.hi * sa)
                 + simd_reduce_add(out.hi.lo * signs) - simd_reduce_add(out.hi.hi);
  return early + c->tailLevel * 0.35355339f * simd_make_float2(left, rightOut);
}

void cs_room_process(CSRoom *r, const CSParams *p, CSFrame *buffer, int n) {
  double mix = p->room ? p->roomMix : 0;
  if (mix <= 0 && r->wet.value == 0 && r->dry.value == 1) {
    cs_room_reset(r);
    r->configured = false;
    return;
  }

  // A different room: fade the old one out, start the new one from silence.
  bool wanted = p->room;
  if (wanted && (!r->configured || (r->fade <= 0 && memcmp(&r->config, &p->roomConfig, sizeof(CSRoomConfig)) != 0))) {
    cs_room_reset(r);
    r->config = p->roomConfig;
    r->configured = true;
    r->fade = 0;
  }
  bool switching = wanted && memcmp(&r->config, &p->roomConfig, sizeof(CSRoomConfig)) != 0;
  double fadeStep = (switching ? -1 : 1) / (0.030 * r->rate);
  r->used = true;

  // Equal-power blend, so turning the room up makes it wetter, not louder.
  double angle = mix * CS_PI / 2 * 0.72, dry, wet;
  double dryStep = cs_glide(&r->dry, mix > 0 ? cos(angle) : 1, r->tau, n, &dry);
  double wetStep = cs_glide(&r->wet, sin(angle), r->tau, n, &wet);

  const CSRoomConfig *c = &r->config;
  simd_float16 gain, pole;
  for (int i = 0; i < LINES; i++) { gain[i] = c->gain[i]; pole[i] = c->pole[i]; }

  for (int i = 0; i < n; i++) {
    dry += dryStep;
    wet += wetStep;
    r->fade = cs_clamp(r->fade + fadeStep, 0, 1);
    simd_float2 x = simd_float(buffer[i]), out;
    if (r->factor == 1) {
      out = room_tick(r, c, gain, pole, x);
      out = simd_float(cs_biquad(&r->high, &r->highState, simd_double(out)));
    } else {
      r->historyWrite = (r->historyWrite + 1) & r->historyMask;
      r->history[r->historyWrite] = x;
      if (r->phase == 0) {
        simd_float2 low = simd_make_float2(0, 0);
        for (int k = 0; k < r->taps; k++) low += r->filter[k] * r->history[(r->historyWrite - k) & r->historyMask];
        low = room_tick(r, c, gain, pole, low);
        r->wetWrite = (r->wetWrite + 1) & 15;
        r->wetHistory[r->wetWrite] = simd_float(cs_biquad(&r->high, &r->highState, simd_double(low)));
      }
      out = simd_make_float2(0, 0);
      for (int k = 0; k < 12; k++) out += r->filter[k * r->factor + r->phase] * r->wetHistory[(r->wetWrite - k) & 15];
      out *= r->factor;
      if (++r->phase == r->factor) r->phase = 0;
    }
    buffer[i] = dry * buffer[i] + (wet * r->fade) * simd_double(out);
  }
}
