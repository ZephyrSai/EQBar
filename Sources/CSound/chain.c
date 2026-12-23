#include "internal.h"
#if defined(__x86_64__)
#include <xmmintrin.h>
#endif

// MARK: Parameters

CSParams *cs_params_create(void) {
  CSParams *p = calloc(1, sizeof *p);
  p->headroom = p->boost = 1;
  p->width = 1;
  p->autoLevelTarget = -16;
  return p;
}

void cs_params_free(CSParams *p) { free(p); }

static CSSection section(const double *l, const double *r) {
  static const double off[5] = { 1, 0, 0, 0, 0 };
  for (int i = 0; i < 5; i++) {                          // a filter made of nonsense does nothing instead
    if (!(fabs(l[i]) < 1e4)) l = off;
    if (!(fabs(r[i]) < 1e4)) r = off;
  }
  return (CSSection){ simd_make_double2(l[0], r[0]), simd_make_double2(l[1], r[1]), simd_make_double2(l[2], r[2]),
                      simd_make_double2(l[3], r[3]), simd_make_double2(l[4], r[4]) };
}

void cs_params_add(CSParams *p, int bank, const double *left, const double *right) {
  if (bank < 0 || bank >= CS_BANKS || p->count[bank] >= CS_BANK_SECTIONS) return;
  p->sections[bank][p->count[bank]++] = section(left, right);
}

// MARK: Chain

enum { SCRATCH = 1024 };

struct CSChain {
  double rate, tau;
  int hop, rampFrames;
  CSCascade eq, bass, correction;
  CSGlide headroom, boost, original, match;
  CSEffects effects;
  CSStage stage;
  CSLeveler leveler;
  CSRoom *room;
  CSLimiter limiter;
  CSLoudness dryLoudness, wetLoudness;
  bool started;
  _Atomic float inputPeak, outputLeft, outputRight, reduction, levelGain, inputLUFS, outputLUFS;
};

CSChain *cs_chain_create(double rate) {
  CSChain *c = calloc(1, sizeof *c);
  c->rate = rate;
  c->tau = 0.012 * rate;
  c->hop = (int)cs_clamp(rate / 750, 48, SCRATCH);      // ~1.3 ms: how often slow controls update
  c->rampFrames = (int)(0.030 * rate);
  cs_cascade_init(&c->eq, CS_BANK_SECTIONS);
  cs_cascade_init(&c->bass, CS_BANK_SECTIONS);
  cs_cascade_init(&c->correction, CS_BANK_SECTIONS);
  c->headroom.value = c->boost.value = c->match.value = 1;
  cs_effects_init(&c->effects, rate);
  cs_stage_init(&c->stage, rate);
  cs_leveler_init(&c->leveler, rate);
  c->room = cs_room_create(rate);
  cs_limiter_init(&c->limiter, rate);
  cs_loudness_init(&c->dryLoudness, rate);
  cs_loudness_init(&c->wetLoudness, rate);
  c->inputLUFS = c->outputLUFS = -120;
  return c;
}

void cs_chain_free(CSChain *c) {
  if (!c) return;
  cs_cascade_free(&c->eq);
  cs_cascade_free(&c->bass);
  cs_cascade_free(&c->correction);
  cs_stage_free(&c->stage);
  cs_room_free(c->room);
  cs_limiter_free(&c->limiter);
  free(c);
}

void cs_chain_reset(CSChain *c) {
  cs_cascade_reset(&c->eq);
  cs_cascade_reset(&c->bass);
  cs_cascade_reset(&c->correction);
  cs_effects_reset(&c->effects);
  cs_stage_reset(&c->stage);
  cs_leveler_reset(&c->leveler);
  cs_room_reset(c->room);
  cs_limiter_reset(&c->limiter);
  cs_loudness_reset(&c->dryLoudness);
  cs_loudness_reset(&c->wetLoudness);
  c->inputPeak = c->outputLeft = c->outputRight = c->reduction = 0;
}

/// Bad numbers got into the chain: start over from silence instead of feeding on them.
static void recover(CSChain *c, CSFrame *buffer, int n) {
  cs_clear(buffer, n);
  cs_chain_reset(c);
  c->leveler.levelDB = c->leveler.nightDB = c->leveler.nightLevel = 0;
  c->leveler.gain = 1;
  CSLoudness *meters[] = { &c->dryLoudness, &c->wetLoudness, &c->leveler.meter };
  for (int i = 0; i < 3; i++) meters[i]->average = meters[i]->heard = 0;
}

int cs_chain_latency(const CSChain *c) { return c->limiter.latency; }
int cs_chain_filters(const CSChain *c) { return c->eq.active + c->bass.active + c->correction.active; }

static void apply_gain(CSGlide *g, double target, double tau, CSFrame *buffer, int n) {
  if (g->value == 1 && target == 1) return;
  double gain, step = cs_glide(g, target, tau, n, &gain);
  for (int i = 0; i < n; i++) { gain += step; buffer[i] *= gain; }
}

static void falling_peak(_Atomic float *meter, double peak, double fall) {
  float old = atomic_load_explicit(meter, memory_order_relaxed) * (float)fall;
  atomic_store_explicit(meter, peak > old ? (float)peak : old, memory_order_relaxed);
}

static void process_hop(CSChain *c, const CSParams *p, CSFrame *buffer, const CSFrame *dry, int n) {
  double fall = exp(-n / (0.35 * c->rate));
  double inputPeak = 0;
  for (int i = 0; i < n; i++) inputPeak = fmax(inputPeak, cs_max2(simd_abs(dry[i])));
  falling_peak(&c->inputPeak, inputPeak, fall);
  cs_loudness_add(&c->dryLoudness, dry, n);

  apply_gain(&c->headroom, p->headroom, c->tau, buffer, n);
  int ramp = c->started ? c->rampFrames : 1;
  cs_cascade_set(&c->eq, p->sections[CS_EQ], p->count[CS_EQ], ramp);
  cs_cascade_process(&c->eq, buffer, n);
  cs_cascade_set(&c->bass, p->sections[CS_BASS], p->count[CS_BASS], ramp);
  cs_cascade_process(&c->bass, buffer, n);
  cs_effects_process(&c->effects, p, buffer, n);
  cs_cascade_set(&c->stage.voice, p->sections[CS_VOICE], p->count[CS_VOICE], ramp);
  cs_stage_process(&c->stage, p, buffer, n);
  cs_leveler_process(&c->leveler, p, buffer, n);
  cs_room_process(c->room, p, buffer, n);
  cs_cascade_set(&c->correction, p->sections[CS_CORRECTION], p->count[CS_CORRECTION], ramp);
  cs_cascade_process(&c->correction, buffer, n);
  c->started = true;
  cs_loudness_add(&c->wetLoudness, buffer, n);

  // Compare: the untouched sound, played as loud as the processed one. The processed path keeps
  // running underneath, so switching back is instant too.
  if (p->original || c->original.value > 0) {
    double difference = cs_lufs(c->wetLoudness.average) - cs_lufs(c->dryLoudness.average);
    bool known = c->dryLoudness.heard > 0.2 && c->wetLoudness.heard > 0.2;
    double amount, match;
    double matchStep = cs_glide(&c->match, known ? cs_linear(cs_clamp(difference, -30, 30)) : 1, 20 * c->tau, n, &match);
    double step = cs_glide(&c->original, p->original ? 1 : 0, c->tau, n, &amount);
    for (int i = 0; i < n; i++) {
      amount += step;
      match += matchStep;
      buffer[i] += amount * (match * dry[i] - buffer[i]);
    }
  } else if (c->dryLoudness.heard > 0.2) {
    c->match.value = cs_linear(cs_clamp(cs_lufs(c->wetLoudness.average) - cs_lufs(c->dryLoudness.average), -30, 30));
  }

  apply_gain(&c->boost, p->boost, c->tau, buffer, n);
  cs_limiter_process(&c->limiter, p->limiter, buffer, n);

  CSFrame peak = cs_frame(0), sum = cs_frame(0);
  for (int i = 0; i < n; i++) { peak = simd_max(peak, simd_abs(buffer[i])); sum += buffer[i]; }
  if (!isfinite(sum.x + sum.y)) { recover(c, buffer, n); peak = cs_frame(0); }
  falling_peak(&c->outputLeft, peak.x, fall);
  falling_peak(&c->outputRight, peak.y, fall);
  double reduction = c->limiter.lowestGain < 1 ? -cs_db(c->limiter.lowestGain) : 0;
  falling_peak(&c->reduction, reduction, fall);
  atomic_store_explicit(&c->levelGain, (float)(c->leveler.levelDB + c->leveler.nightDB), memory_order_relaxed);
  atomic_store_explicit(&c->inputLUFS, (float)cs_lufs(c->dryLoudness.average), memory_order_relaxed);
  atomic_store_explicit(&c->outputLUFS, (float)cs_lufs(c->wetLoudness.average), memory_order_relaxed);
}

void cs_chain_process(CSChain *c, const CSParams *p, CSFrame *buffer, const CSFrame *dry, int frames) {
  while (frames > 0) {
    int n = cs_min(frames, c->hop);
    process_hop(c, p, buffer, dry, n);
    buffer += n;
    dry += n;
    frames -= n;
  }
}

CSMeters cs_chain_meters(const CSChain *c) {
  CSChain *m = (CSChain *)c;
#define READ(field) atomic_load_explicit(&m->field, memory_order_relaxed)
  return (CSMeters){ READ(inputPeak), READ(outputLeft), READ(outputRight), READ(reduction), READ(levelGain),
                     READ(inputLUFS), READ(outputLUFS) };
#undef READ
}

// MARK: App strips

struct CSStrip {
  double rate;
  CSCascade eq;
  CSGlide gain;
  CSFrame scratch[SCRATCH];
};

CSStrip *cs_strip_create(double rate) {
  CSStrip *s = calloc(1, sizeof *s);
  s->rate = rate;
  cs_cascade_init(&s->eq, 12);
  s->gain.value = 1;
  return s;
}

void cs_strip_free(CSStrip *s) {
  if (!s) return;
  cs_cascade_free(&s->eq);
  free(s);
}

void cs_strip_add(CSStripParams *p, const double *left, const double *right) {
  if (p->count < 12) p->sections[p->count++] = section(left, right);
}

double cs_strip_mix(CSStrip *s, const CSStripParams *p, const float *left, int leftStride, const float *right,
                    int rightStride, double duck, CSFrame *mix, int frames) {
  double loudest = 0, target = p->gain * (p->priority ? 1 : duck);
  cs_cascade_set(&s->eq, p->sections, p->count, (int)(0.030 * s->rate));
  while (frames > 0) {
    int n = cs_min(frames, SCRATCH);
    for (int i = 0; i < n; i++) s->scratch[i] = simd_make_double2(left[i * leftStride], right[i * rightStride]);
    loudest = fmax(loudest, cs_peak_and_clean(s->scratch, n));     // one bad sample would stay in the filters for good
    cs_cascade_process(&s->eq, s->scratch, n);
    if (s->gain.value == target) {
      if (target == 1) for (int i = 0; i < n; i++) mix[i] += s->scratch[i];
      else if (target != 0) for (int i = 0; i < n; i++) mix[i] += target * s->scratch[i];
    } else {
      double gain, step = cs_glide(&s->gain, target, 0.012 * s->rate, n, &gain);
      for (int i = 0; i < n; i++) { gain += step; mix[i] += gain * s->scratch[i]; }
    }
    left += n * leftStride;
    right += n * rightStride;
    mix += n;
    frames -= n;
  }
  return loudest;
}

double cs_ducker_advance(CSDucker *d, bool active, double depth, double seconds) {
  if (active) d->hold = 1.2;                             // ride through gaps between words
  else d->hold -= seconds;
  bool down = d->hold > 0;
  double target = down ? depth : 1;
  d->gain += (target - d->gain) * (1 - exp(-seconds / (down ? 0.08 : 0.45)));
  if (fabs(d->gain - target) < 1e-4) d->gain = target;
  return d->gain;
}

// MARK: Output

struct CSOutput {
  double smoothing;
  CSFrame fromLeft, fromRight;
  simd_float2 *delay;
  int mask, write, filled, current, next, fadeLeft, fadeFrames;
};

CSOutput *cs_output_create(double rate, double maxDelay) {
  CSOutput *o = calloc(1, sizeof *o);                    // starts silent and fades in
  o->smoothing = 1 - exp(-1 / (0.012 * rate));
  int size = cs_next_power((int)(rate * maxDelay) + 2);
  o->delay = calloc(size, sizeof(simd_float2));
  o->mask = size - 1;
  o->fadeFrames = (int)(0.025 * rate);
  return o;
}

void cs_output_free(CSOutput *o) {
  if (!o) return;
  free(o->delay);
  free(o);
}

void cs_output_reset(CSOutput *o) { o->filled = 0; }

/// What went in `frames` ago; silence from before the line was last switched on.
static inline CSFrame delayed(const CSOutput *o, int frames) {
  return frames < o->filled ? simd_double(o->delay[(o->write - frames) & o->mask]) : cs_frame(0);
}

void cs_output_write(CSOutput *o, const CSOutputParams *p, const CSFrame *input, float *left, int leftStride,
                     float *right, int rightStride, int frames) {
  int wanted = p->delay < 0 ? 0 : cs_min(p->delay, o->mask);
  bool gliding = !simd_all(o->fromLeft == p->fromLeft) || !simd_all(o->fromRight == p->fromRight);
  for (int i = 0; i < frames; i++) {
    CSFrame x = input[i];
    if (wanted || o->current || o->fadeLeft) {
      o->write = (o->write + 1) & o->mask;
      o->delay[o->write] = simd_float(x);
      if (o->filled <= o->mask) o->filled++;
      if (o->fadeLeft == 0 && wanted != o->current) { o->next = wanted; o->fadeLeft = o->fadeFrames; }
      x = delayed(o, o->current);
      if (o->fadeLeft > 0) {
        double mix = 1 - (double)o->fadeLeft / o->fadeFrames;
        x += mix * (delayed(o, o->next) - x);
        if (--o->fadeLeft == 0) o->current = o->next;
      }
    } else {
      o->filled = 0;
    }
    if (gliding) {
      o->fromLeft += (p->fromLeft - o->fromLeft) * o->smoothing;
      o->fromRight += (p->fromRight - o->fromRight) * o->smoothing;
    }
    CSFrame y = o->fromLeft * x.x + o->fromRight * x.y;
    if (right) {
      left[i * leftStride] = (float)y.x;
      right[i * rightStride] = (float)y.y;
    } else {
      left[i * leftStride] = (float)(0.5 * (y.x + y.y));
    }
  }
  if (gliding && simd_all(simd_abs(o->fromLeft - p->fromLeft) + simd_abs(o->fromRight - p->fromRight) < 1e-5)) {
    o->fromLeft = p->fromLeft;
    o->fromRight = p->fromRight;
  }
}

// MARK: Ring

struct CSRing {
  float *data;
  int64_t mask;
  _Atomic int64_t written, read, dropped;
};

CSRing *cs_ring_create(int frames) {
  CSRing *r = calloc(1, sizeof *r);
  int size = cs_next_power(frames);
  r->data = calloc(size, 2 * sizeof(float));
  r->mask = size - 1;
  return r;
}

void cs_ring_free(CSRing *r) {
  if (!r) return;
  free(r->data);
  free(r);
}

void cs_ring_write(CSRing *r, const CSFrame *input, int frames) {
  int64_t at = atomic_load_explicit(&r->written, memory_order_relaxed);
  if (at + frames - atomic_load_explicit(&r->read, memory_order_acquire) > r->mask + 1) {
    atomic_fetch_add_explicit(&r->dropped, frames, memory_order_relaxed);
    return;
  }
  for (int i = 0; i < frames; i++) {
    float *slot = r->data + 2 * ((at + i) & r->mask);
    slot[0] = (float)input[i].x;
    slot[1] = (float)input[i].y;
  }
  atomic_store_explicit(&r->written, at + frames, memory_order_release);
}

int cs_ring_read(CSRing *r, float *out, int maxFrames) {
  int64_t at = atomic_load_explicit(&r->read, memory_order_relaxed);
  int64_t ready = atomic_load_explicit(&r->written, memory_order_acquire) - at;
  int n = (int)(ready < maxFrames ? ready : maxFrames);
  for (int i = 0; i < n; i++) memcpy(out + 2 * i, r->data + 2 * ((at + i) & r->mask), 2 * sizeof(float));
  atomic_store_explicit(&r->read, at + n, memory_order_release);
  return n;
}

int64_t cs_ring_dropped(const CSRing *r) { return atomic_load(&((CSRing *)r)->dropped); }

// MARK: Helpers

uint64_t cs_fast_math_begin(void) {
#if defined(__aarch64__)
  uint64_t saved;
  __asm__ volatile("mrs %0, fpcr" : "=r"(saved));
  __asm__ volatile("msr fpcr, %0" :: "r"(saved | (1ull << 24)));
  return saved;
#elif defined(__x86_64__)
  uint64_t saved = _mm_getcsr();
  _mm_setcsr((unsigned)saved | 0x8040);
  return saved;
#else
  return 0;
#endif
}

void cs_fast_math_end(uint64_t saved) {
#if defined(__aarch64__)
  __asm__ volatile("msr fpcr, %0" :: "r"(saved));
#elif defined(__x86_64__)
  _mm_setcsr((unsigned)saved);
#endif
}

void cs_split(const CSFrame *input, float *left, float *right, int frames) {
  for (int i = 0; i < frames; i++) { left[i] = (float)input[i].x; right[i] = (float)input[i].y; }
}

void cs_join(const float *left, const float *right, CSFrame *output, int frames) {
  for (int i = 0; i < frames; i++) output[i] = simd_make_double2(left[i], right[i]);
}

void cs_clear(CSFrame *buffer, int frames) { memset(buffer, 0, frames * sizeof(CSFrame)); }

double cs_peak_and_clean(CSFrame *buffer, int frames) {
  CSFrame peak = cs_frame(0), sum = cs_frame(0);
  for (int i = 0; i < frames; i++) {
    peak = simd_max(peak, simd_abs(buffer[i]));
    sum += buffer[i];
  }
  if (isfinite(sum.x + sum.y) && cs_max2(peak) < 1e3) return cs_max2(peak);
  // Something upstream produced garbage: drop those samples rather than let filters ring on them.
  peak = cs_frame(0);
  for (int i = 0; i < frames; i++) {
    if (!isfinite(buffer[i].x) || fabs(buffer[i].x) > 1e3) buffer[i].x = 0;
    if (!isfinite(buffer[i].y) || fabs(buffer[i].y) > 1e3) buffer[i].y = 0;
    peak = simd_max(peak, simd_abs(buffer[i]));
  }
  return cs_max2(peak);
}

void cs_add_awake_noise(CSFrame *buffer, int frames, uint32_t *seed) {
  uint32_t s = *seed | 1;
  for (int i = 0; i < frames; i++) {
    s ^= s << 13; s ^= s >> 17; s ^= s << 5;
    double v = ((int32_t)s) * (3.0e-7 / 2147483648.0);
    buffer[i] += simd_make_double2(v, -v);
  }
  *seed = s;
}
