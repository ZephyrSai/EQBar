#ifndef EQBAR_CSOUND_H
#define EQBAR_CSOUND_H

// EQBar's real-time signal chain. Everything here is safe to call from the audio thread except the
// functions marked "setup": no allocation, no locks, no system calls.

#include <simd/simd.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// One stereo sample: x = left (or mid), y = right (or side).
typedef simd_double2 CSFrame;

/// One second-order filter section per channel (a0 normalised to 1).
typedef struct { CSFrame b0, b1, b2, a1, a2; } CSSection;

// MARK: Room

/// Musical description of a room.
typedef struct {
  double rt60;          // seconds
  double preDelay;      // seconds
  double size;          // seconds: average delay-line length
  double damping;       // Hz at which the tail decays twice as fast as the lows
  double early;         // 0–1, share of early reflections
  double diffusion;     // 0–1
} CSRoomShape;

/// Everything the audio thread needs, worked out ahead of time by `cs_room_design`.
typedef struct {
  int32_t length[16];
  float gain[16];       // broadband loss per pass
  float pole[16];       // treble loss per pass
  int32_t diffuser[2][4];
  float diffusion;
  int32_t earlyTime[2][12];
  float earlyGain[2][12];
  int32_t preDelay;
  float tailLevel;
  float inputPole;
} CSRoomConfig;

/// Rate the room runs at for a given device rate (never above 96 kHz).
double cs_room_rate(double sampleRate);
/// Setup. Pure function of its inputs.
CSRoomConfig cs_room_design(double sampleRate, CSRoomShape shape);

// MARK: Parameters

enum { CS_EQ = 0, CS_BASS, CS_CORRECTION, CS_VOICE, CS_BANKS };
enum { CS_BANK_SECTIONS = 72 };                     // 64 bands plus the few a bank adds itself

typedef struct {
  double headroom;                 // linear gain before the tone filters
  int32_t count[CS_BANKS];
  CSSection sections[CS_BANKS][CS_BANK_SECTIONS];   // CS_VOICE works on mid/side
  float warmth, clarity, tube;     // 0–1
  float width;                     // 0 mono – 1 unchanged – 2
  float crossfeed;                 // 0–1
  float night;                     // 0–1
  bool autoLevel;
  float autoLevelTarget;           // LUFS
  bool room;
  float roomMix;                   // 0–1
  CSRoomConfig roomConfig;
  double boost;                    // linear, before the limiter
  bool limiter;
  bool original;                   // play the untouched input at matched loudness
} CSParams;

/// Setup.
CSParams *cs_params_create(void);
void cs_params_free(CSParams *params);
/// Appends one filter; coefficients are b0 b1 b2 a1 a2 for left (mid) and right (side).
void cs_params_add(CSParams *params, int bank, const double *left, const double *right);

// MARK: Chain

typedef struct CSChain CSChain;

typedef struct {
  float inputPeak, outputPeakLeft, outputPeakRight;   // linear, falling meters
  float reduction;       // dB the limiter is taking off (positive)
  float levelGain;       // dB from auto level and night mode
  float inputLoudness, outputLoudness;                // LUFS, last few seconds
} CSMeters;

CSChain *cs_chain_create(double sampleRate);          // setup
void cs_chain_free(CSChain *chain);                   // setup
/// Clears filter memories and tails, e.g. after a long silence.
void cs_chain_reset(CSChain *chain);
/// Delay the limiter's look-ahead adds, in frames.
int cs_chain_latency(const CSChain *chain);
/// Tone filters running at the moment; ones that do nothing are skipped.
int cs_chain_filters(const CSChain *chain);
/// `buffer` is processed in place; `dry` is the same audio before plugins and impulse response.
void cs_chain_process(CSChain *chain, const CSParams *params, CSFrame *buffer, const CSFrame *dry, int frames);
CSMeters cs_chain_meters(const CSChain *chain);

// MARK: App strip (per-app equalizer, volume and ducking)

typedef struct CSStrip CSStrip;
typedef struct {
  double gain;
  int32_t count;
  CSSection sections[12];
  bool priority;        // other strips step back while this one is audible
} CSStripParams;

CSStrip *cs_strip_create(double sampleRate);          // setup
void cs_strip_free(CSStrip *strip);                   // setup
void cs_strip_add(CSStripParams *params, const double *left, const double *right);
/// Adds the app's audio to `mix`. `duck` (linear) applies unless the strip has priority.
/// Returns the strip's peak before volume.
double cs_strip_mix(CSStrip *strip, const CSStripParams *params, const float *left, int leftStride,
                    const float *right, int rightStride, double duck, CSFrame *mix, int frames);

typedef struct { double gain; double hold; } CSDucker;
/// Moves the ducking gain; call once per block with whether a priority app is audible.
double cs_ducker_advance(CSDucker *ducker, bool active, double depth, double seconds);

// MARK: Output (volume, balance, delay)

typedef struct CSOutput CSOutput;
typedef struct {
  CSFrame fromLeft;     // how much of the left channel goes to left and right
  CSFrame fromRight;
  int32_t delay;        // frames
} CSOutputParams;

CSOutput *cs_output_create(double sampleRate, double maxDelaySeconds);   // setup
void cs_output_free(CSOutput *output);                                   // setup
void cs_output_reset(CSOutput *output);
/// Writes the finished audio to a device. `right` may be NULL for one-channel devices.
void cs_output_write(CSOutput *output, const CSOutputParams *params, const CSFrame *input,
                     float *left, int leftStride, float *right, int rightStride, int frames);

// MARK: Convolver (impulse responses)

typedef struct CSConvolver CSConvolver;
/// Setup. `channels` is 1, 2 (left, right) or 4 (LL, LR, RL, RR); `impulse[c]` holds `length` samples.
CSConvolver *cs_convolver_create(const float *const *impulse, int channels, int length, double sampleRate);
void cs_convolver_free(CSConvolver *convolver);
int cs_convolver_latency(const CSConvolver *convolver);
void cs_convolver_process(CSConvolver *convolver, CSFrame *buffer, int frames);
void cs_convolver_reset(CSConvolver *convolver);

// MARK: Ring (audio thread → file writer)

typedef struct CSRing CSRing;
CSRing *cs_ring_create(int frames);                   // setup; rounded up to a power of two
void cs_ring_free(CSRing *ring);
/// Audio thread. Drops the block (and counts it) when the reader is too far behind.
void cs_ring_write(CSRing *ring, const CSFrame *input, int frames);
/// Reader thread. Interleaved stereo floats; returns frames read.
int cs_ring_read(CSRing *ring, float *interleaved, int maxFrames);
int64_t cs_ring_dropped(const CSRing *ring);

// MARK: Small helpers

/// Treats denormal numbers as zero while the audio thread runs, so decaying tails stay cheap.
uint64_t cs_fast_math_begin(void);
void cs_fast_math_end(uint64_t saved);
/// Interleaved frames ↔ separate float channels.
void cs_split(const CSFrame *input, float *left, float *right, int frames);
void cs_join(const float *left, const float *right, CSFrame *output, int frames);
void cs_clear(CSFrame *buffer, int frames);
/// Largest absolute sample; replaces anything that isn't a number with silence.
double cs_peak_and_clean(CSFrame *buffer, int frames);
/// Inaudible noise (about -130 dBFS) that stops converters from muting themselves.
void cs_add_awake_noise(CSFrame *buffer, int frames, uint32_t *seed);

#ifdef __cplusplus
}
#endif
#endif
