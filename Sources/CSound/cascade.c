#include "internal.h"

// RBJ Audio EQ Cookbook designs for the chain's own fixed filters.
CSBiquad cs_design_lowpass(double f, double q, double rate) {
  double w = 2 * CS_PI * cs_clamp(f, 1, rate * 0.49) / rate, cw = cos(w), alpha = sin(w) / (2 * q), a0 = 1 + alpha;
  return (CSBiquad){ (1 - cw) / 2 / a0, (1 - cw) / a0, (1 - cw) / 2 / a0, -2 * cw / a0, (1 - alpha) / a0 };
}

CSBiquad cs_design_highpass(double f, double q, double rate) {
  double w = 2 * CS_PI * cs_clamp(f, 1, rate * 0.49) / rate, cw = cos(w), alpha = sin(w) / (2 * q), a0 = 1 + alpha;
  return (CSBiquad){ (1 + cw) / 2 / a0, -(1 + cw) / a0, (1 + cw) / 2 / a0, -2 * cw / a0, (1 - alpha) / a0 };
}

static CSSection identity(void) {
  CSSection s = { cs_frame(1), cs_frame(0), cs_frame(0), cs_frame(0), cs_frame(0) };
  return s;
}

static bool same(const CSSection *a, const CSSection *b) { return memcmp(a, b, sizeof(CSSection)) == 0; }

void cs_cascade_init(CSCascade *c, int capacity) {
  memset(c, 0, sizeof *c);
  c->capacity = capacity;
  c->current = calloc(capacity, sizeof(CSSection));
  c->step = calloc(capacity, sizeof(CSSection));
  c->target = calloc(capacity, sizeof(CSSection));
  c->state = calloc(capacity, sizeof(CSBiquadState));
}

void cs_cascade_free(CSCascade *c) {
  free(c->current); free(c->step); free(c->target); free(c->state);
}

void cs_cascade_reset(CSCascade *c) {
  memset(c->state, 0, c->capacity * sizeof(CSBiquadState));
}

/// Glides every filter to its new coefficients. The set of stable (a1, a2) pairs is convex, so each
/// step on the straight line between two stable filters is stable too.
void cs_cascade_set(CSCascade *c, const CSSection *target, int count, int rampFrames) {
  count = cs_min(count, c->capacity);
  CSSection off = identity();
  while (count > 0 && same(&target[count - 1], &off)) count--;      // filters at the end that do nothing
  bool changed = count > c->active;
  for (int i = 0; i < c->active && !changed; i++) changed = !same(&c->target[i], i < count ? &target[i] : &off);
  if (!changed) return;

  for (int i = c->active; i < count; i++) {
    c->current[i] = off;
    memset(&c->state[i], 0, sizeof(CSBiquadState));
  }
  if (count > c->active) c->active = count;
  c->rampLeft = rampFrames;
  CSFrame scale = cs_frame(1.0 / rampFrames);
  for (int i = 0; i < c->active; i++) {
    c->target[i] = i < count ? target[i] : off;
    c->step[i].b0 = (c->target[i].b0 - c->current[i].b0) * scale;
    c->step[i].b1 = (c->target[i].b1 - c->current[i].b1) * scale;
    c->step[i].b2 = (c->target[i].b2 - c->current[i].b2) * scale;
    c->step[i].a1 = (c->target[i].a1 - c->current[i].a1) * scale;
    c->step[i].a2 = (c->target[i].a2 - c->current[i].a2) * scale;
  }
}

/// Four filters per pass over the buffer. Each filter has to wait for its own previous sample, so
/// running four side by side keeps the processor busy during those waits: about 3× faster than one by one.
static void four_steady(CSCascade *c, int first, CSFrame *buffer, int n) {
  const CSSection *s = c->current + first;
  CSBiquadState *state = c->state + first;
  const CSSection a = s[0], b = s[1], d = s[2], e = s[3];
  CSBiquadState za = state[0], zb = state[1], zd = state[2], ze = state[3];
#define STEP(f, z, in, out) CSFrame out = f.b0 * in + z.z1; \
    z.z1 = f.b1 * in - f.a1 * out + z.z2; z.z2 = f.b2 * in - f.a2 * out;
  for (int i = 0; i < n; i++) {
    CSFrame x = buffer[i];
    STEP(a, za, x, y1) STEP(b, zb, y1, y2) STEP(d, zd, y2, y3) STEP(e, ze, y3, y4)
    buffer[i] = y4;
  }
#undef STEP
  state[0] = za; state[1] = zb; state[2] = zd; state[3] = ze;
}

void cs_cascade_process(CSCascade *c, CSFrame *buffer, int frames) {
  while (frames > 0 && c->active > 0) {
    bool ramping = c->rampLeft > 0;
    int n = ramping ? cs_min(frames, c->rampLeft) : frames;
    int k = 0;
    if (!ramping) for (; k + 4 <= c->active; k += 4) four_steady(c, k, buffer, n);
    for (; k < c->active; k++) {
      CSSection s = c->current[k];
      CSFrame z1 = c->state[k].z1, z2 = c->state[k].z2;
      if (ramping) {
        const CSSection d = c->step[k];
        for (int i = 0; i < n; i++) {
          s.b0 += d.b0; s.b1 += d.b1; s.b2 += d.b2; s.a1 += d.a1; s.a2 += d.a2;
          CSFrame x = buffer[i], y = s.b0 * x + z1;
          z1 = s.b1 * x - s.a1 * y + z2;
          z2 = s.b2 * x - s.a2 * y;
          buffer[i] = y;
        }
        c->current[k] = s;
      } else {
        for (int i = 0; i < n; i++) {
          CSFrame x = buffer[i], y = s.b0 * x + z1;
          z1 = s.b1 * x - s.a1 * y + z2;
          z2 = s.b2 * x - s.a2 * y;
          buffer[i] = y;
        }
      }
      c->state[k].z1 = z1;
      c->state[k].z2 = z2;
    }
    if (ramping && (c->rampLeft -= n) == 0) {
      CSSection off = identity();
      memcpy(c->current, c->target, c->active * sizeof(CSSection));
      while (c->active > 0 && same(&c->target[c->active - 1], &off)) c->active--;
    }
    buffer += n;
    frames -= n;
  }
}
