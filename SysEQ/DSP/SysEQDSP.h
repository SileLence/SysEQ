#ifndef SysEQDSP_h
#define SysEQDSP_h

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define SYSEQ_MAX_BANDS 24
#define SYSEQ_MAX_STAGES 4

typedef enum {
    SYSEQ_FILTER_BELL = 0,
    SYSEQ_FILTER_LOW_SHELF = 1,
    SYSEQ_FILTER_HIGH_SHELF = 2,
    SYSEQ_FILTER_LOW_CUT = 3,
    SYSEQ_FILTER_HIGH_CUT = 4,
    SYSEQ_FILTER_NOTCH = 5,
    SYSEQ_FILTER_TILT_SHELF = 7
} SysEQFilterType;

typedef enum {
    SYSEQ_SLOPE_6_DB = 1,
    SYSEQ_SLOPE_12_DB = 2,
    SYSEQ_SLOPE_18_DB = 3,
    SYSEQ_SLOPE_24_DB = 4,
    SYSEQ_SLOPE_36_DB = 6,
    SYSEQ_SLOPE_48_DB = 8
} SysEQSlope;

typedef enum {
    SYSEQ_CHANNEL_STEREO = 0,
    SYSEQ_CHANNEL_LEFT = 1,
    SYSEQ_CHANNEL_RIGHT = 2
} SysEQChannelMode;

typedef struct {
    bool enabled;
    SysEQFilterType type;
    double frequency_hz;
    double gain_db;
    double q;
    SysEQSlope slope;
    SysEQChannelMode channel_mode;
    /// Optional stable band identifier (0 = match by slot index for legacy C callers).
    uint64_t band_id;
} SysEQBandParams;

typedef struct {
    bool bypassed;
    double preamp_db;
} SysEQGlobalParams;

typedef struct SysEQEngine SysEQEngine;

/// Allocates and initializes a 64-bit DSP engine for the given sample rate.
SysEQEngine *syseq_engine_create(double sample_rate);

/// Destroys a DSP engine instance and frees all resources.
void syseq_engine_destroy(SysEQEngine *engine);

/// Resets internal filter delay states to zero (call when stream restarts or seeks).
void syseq_engine_reset(SysEQEngine *engine);

/// Returns a sensible default band parameter struct (Bell, 1000 Hz, 0 dB, Q = 1.0).
SysEQBandParams syseq_default_band_params(void);

/// Updates sample rate (thread-safe; coefficients are recalculated cleanly).
void syseq_engine_set_sample_rate(SysEQEngine *engine, double sample_rate);

/// Lock-free / wait-free publish of all EQ bands and global settings from control/UI threads.
/// Safe to call concurrently with the real-time audio thread; never blocks the audio thread.
void syseq_engine_update_params(
    SysEQEngine *engine,
    const SysEQBandParams *bands,
    uint32_t band_count,
    SysEQGlobalParams global
);

/// Processes non-interleaved stereo Float32 buffers in-place on the real-time audio thread.
/// Internally converts to 64-bit double for precision, applies parameter smoothing, and writes back Float32.
void syseq_engine_process_stereo(
    SysEQEngine *engine,
    float *left,
    float *right,
    uint32_t frame_count
);

/// Processes interleaved stereo Float32 buffer (L, R, L, R...) in-place on the real-time audio thread.
void syseq_engine_process_interleaved_stereo(
    SysEQEngine *engine,
    float *interleaved_lr,
    uint32_t frame_count
);

/// Computes the exact combined magnitude response in dB for a set of bands at the specified frequencies.
/// Uses the exact same filter design math as the audio processor.
void syseq_compute_magnitude_response(
    const SysEQBandParams *bands,
    uint32_t band_count,
    SysEQGlobalParams global,
    double sample_rate,
    const double *frequencies_hz,
    double *out_magnitudes_db,
    uint32_t point_count
);

/// Computes the exact combined magnitude response in dB for a specific channel (Left, Right, or Stereo).
/// When `channel` is SYSEQ_CHANNEL_LEFT or SYSEQ_CHANNEL_RIGHT, only bands targeting that channel
/// (plus SYSEQ_CHANNEL_STEREO bands) are included.
void syseq_compute_channel_magnitude_response(
    const SysEQBandParams *bands,
    uint32_t band_count,
    SysEQGlobalParams global,
    SysEQChannelMode channel,
    double sample_rate,
    const double *frequencies_hz,
    double *out_magnitudes_db,
    uint32_t point_count
);

/// Computes the magnitude response in dB for a single band at the specified frequencies.
void syseq_compute_band_magnitude_response(
    SysEQBandParams band,
    double sample_rate,
    const double *frequencies_hz,
    double *out_magnitudes_db,
    uint32_t point_count
);

#ifdef __cplusplus
}
#endif

#endif /* SysEQDSP_h */
