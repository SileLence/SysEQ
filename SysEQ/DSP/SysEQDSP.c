#include "SysEQDSP.h"

#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

#define SYSEQ_MIN_FREQ_HZ 10.0
#define SYSEQ_MAX_FREQ_HZ 22000.0
#define SYSEQ_MIN_GAIN_DB -30.0
#define SYSEQ_MAX_GAIN_DB 30.0
#define SYSEQ_MIN_PREAMP_DB -24.0
#define SYSEQ_MAX_PREAMP_DB 24.0
#define SYSEQ_MIN_Q 0.025
#define SYSEQ_MAX_Q 40.0
#define SYSEQ_SMOOTH_BLOCK_FRAMES 16
#define SYSEQ_PARAM_SMOOTH_TIME_SEC 0.015
#define SYSEQ_GAIN_SMOOTH_TIME_SEC 0.008
#define SYSEQ_DIRTY_BIT 0x4u
#define SYSEQ_INDEX_MASK 0x3u

typedef struct {
    double b0, b1, b2;
    double a1, a2;
} BiquadCoeffs;

typedef struct {
    double z1, z2;
} BiquadState;

typedef struct {
    SysEQBandParams bands[SYSEQ_MAX_BANDS];
    uint32_t band_count;
    SysEQGlobalParams global;
    double sample_rate;
    uint64_t version;
} SysEQSnapshot;

typedef struct {
    SysEQBandParams current;
    SysEQBandParams target;
    BiquadCoeffs stages[SYSEQ_MAX_STAGES];
    uint32_t stage_count;
    BiquadState state_l[SYSEQ_MAX_STAGES];
    BiquadState state_r[SYSEQ_MAX_STAGES];
    bool active;
    bool smoothing;
} BandRuntime;

struct SysEQEngine {
    // Triple-buffer control -> audio state
    SysEQSnapshot slots[3];
    SysEQSnapshot latest_published;
    _Atomic uint32_t shared_slot;
    uint32_t writer_slot;
    uint32_t reader_slot;
    pthread_mutex_t writer_mutex;
    uint64_t next_version;
    uint64_t applied_version;

    // Audio-thread-only runtime state
    double sample_rate;
    double param_smooth_coeff;
    double gain_smooth_coeff;

    BandRuntime bands[SYSEQ_MAX_BANDS];
    uint32_t band_count;

    double current_preamp_linear;
    double target_preamp_linear;
    double current_wet_mix;
    double target_wet_mix;
};

static inline double clamp_d(double value, double min_val, double max_val) {
    if (value < min_val) return min_val;
    if (value > max_val) return max_val;
    return value;
}

static inline double db_to_linear(double db) {
    return pow(10.0, db * 0.05);
}

static inline double flush_denormal(double v) {
    return (fabs(v) < 1e-18) ? 0.0 : v;
}

static SysEQBandParams sanitize_band(SysEQBandParams band) {
    band.frequency_hz = clamp_d(band.frequency_hz, SYSEQ_MIN_FREQ_HZ, SYSEQ_MAX_FREQ_HZ);
    band.gain_db = clamp_d(band.gain_db, SYSEQ_MIN_GAIN_DB, SYSEQ_MAX_GAIN_DB);
    band.q = clamp_d(band.q, SYSEQ_MIN_Q, SYSEQ_MAX_Q);

    switch (band.slope) {
        case SYSEQ_SLOPE_6_DB:
        case SYSEQ_SLOPE_12_DB:
        case SYSEQ_SLOPE_18_DB:
        case SYSEQ_SLOPE_24_DB:
        case SYSEQ_SLOPE_36_DB:
        case SYSEQ_SLOPE_48_DB:
            break;
        default:
            band.slope = SYSEQ_SLOPE_12_DB;
            break;
    }

    switch (band.type) {
        case SYSEQ_FILTER_BELL:
        case SYSEQ_FILTER_LOW_SHELF:
        case SYSEQ_FILTER_HIGH_SHELF:
        case SYSEQ_FILTER_LOW_CUT:
        case SYSEQ_FILTER_HIGH_CUT:
        case SYSEQ_FILTER_NOTCH:
        case SYSEQ_FILTER_TILT_SHELF:
            break;
        default:
            band.type = SYSEQ_FILTER_BELL;
            break;
    }
    if (band.channel_mode < SYSEQ_CHANNEL_STEREO || band.channel_mode > SYSEQ_CHANNEL_RIGHT) {
        band.channel_mode = SYSEQ_CHANNEL_STEREO;
    }

    return band;
}

static BiquadCoeffs make_identity_biquad(void) {
    BiquadCoeffs c = {1.0, 0.0, 0.0, 0.0, 0.0};
    return c;
}

static BiquadCoeffs normalize_biquad(double b0, double b1, double b2, double a0, double a1, double a2) {
    if (fabs(a0) < 1e-15) {
        return make_identity_biquad();
    }
    const double inv_a0 = 1.0 / a0;
    BiquadCoeffs c = {
        b0 * inv_a0,
        b1 * inv_a0,
        b2 * inv_a0,
        a1 * inv_a0,
        a2 * inv_a0
    };
    return c;
}

static BiquadCoeffs design_first_order_cut(bool is_high_pass, double w0) {
    const double k = tan(0.5 * w0);
    const double a0 = 1.0 + k;
    const double a1 = k - 1.0;
    if (is_high_pass) {
        return normalize_biquad(1.0, -1.0, 0.0, a0, a1, 0.0);
    } else {
        return normalize_biquad(k, k, 0.0, a0, a1, 0.0);
    }
}

static BiquadCoeffs design_second_order_cut(bool is_high_pass, double w0, double q) {
    const double cos_w0 = cos(w0);
    const double sin_w0 = sin(w0);
    const double alpha = sin_w0 / (2.0 * q);
    const double a0 = 1.0 + alpha;
    const double a1 = -2.0 * cos_w0;
    const double a2 = 1.0 - alpha;

    if (is_high_pass) {
        const double b0 = 0.5 * (1.0 + cos_w0);
        const double b1 = -(1.0 + cos_w0);
        return normalize_biquad(b0, b1, b0, a0, a1, a2);
    } else {
        const double b0 = 0.5 * (1.0 - cos_w0);
        const double b1 = 1.0 - cos_w0;
        return normalize_biquad(b0, b1, b0, a0, a1, a2);
    }
}

static BiquadCoeffs design_first_order_shelf(bool is_high_shelf, double w0, double gain_db) {
    const double a = pow(10.0, gain_db * 0.025);
    const double k = tan(0.5 * w0);
    if (is_high_shelf) {
        const double b0 = a * (a + k);
        const double b1 = a * (k - a);
        const double a0 = 1.0 + a * k;
        const double a1 = a * k - 1.0;
        return normalize_biquad(b0, b1, 0.0, a0, a1, 0.0);
    } else {
        const double b0 = a * (1.0 + a * k);
        const double b1 = a * (a * k - 1.0);
        const double a0 = a + k;
        const double a1 = k - a;
        return normalize_biquad(b0, b1, 0.0, a0, a1, 0.0);
    }
}

static BiquadCoeffs design_second_order_shelf(bool is_high_shelf, double w0, double q, double gain_db) {
    const double a = pow(10.0, gain_db * 0.025);
    const double cos_w0 = cos(w0);
    const double sin_w0 = sin(w0);
    const double alpha = sin_w0 / (2.0 * q);
    const double two_sqrt_a_alpha = 2.0 * sqrt(a) * alpha;

    if (is_high_shelf) {
        const double b0 = a * ((a + 1.0) + (a - 1.0) * cos_w0 + two_sqrt_a_alpha);
        const double b1 = -2.0 * a * ((a - 1.0) + (a + 1.0) * cos_w0);
        const double b2 = a * ((a + 1.0) + (a - 1.0) * cos_w0 - two_sqrt_a_alpha);
        const double a0 = (a + 1.0) - (a - 1.0) * cos_w0 + two_sqrt_a_alpha;
        const double a1 = 2.0 * ((a - 1.0) - (a + 1.0) * cos_w0);
        const double a2 = (a + 1.0) - (a - 1.0) * cos_w0 - two_sqrt_a_alpha;
        return normalize_biquad(b0, b1, b2, a0, a1, a2);
    } else {
        const double b0 = a * ((a + 1.0) - (a - 1.0) * cos_w0 + two_sqrt_a_alpha);
        const double b1 = 2.0 * a * ((a - 1.0) - (a + 1.0) * cos_w0);
        const double b2 = a * ((a + 1.0) - (a - 1.0) * cos_w0 - two_sqrt_a_alpha);
        const double a0 = (a + 1.0) + (a - 1.0) * cos_w0 + two_sqrt_a_alpha;
        const double a1 = -2.0 * ((a - 1.0) + (a + 1.0) * cos_w0);
        const double a2 = (a + 1.0) + (a - 1.0) * cos_w0 - two_sqrt_a_alpha;
        return normalize_biquad(b0, b1, b2, a0, a1, a2);
    }
}

/// Designs a multi-stage Butterworth cascade for High Pass / Low Pass filters (6..48 dB/oct).
static uint32_t design_cut_cascade(bool is_high_pass, SysEQSlope slope, double w0, double user_q, BiquadCoeffs *out_stages) {
    const int order = (int)slope; // 1, 2, 3, 4, 6, 8
    uint32_t count = 0;

    if (order == 1) {
        out_stages[count++] = design_first_order_cut(is_high_pass, w0);
        return count;
    }

    if (order == 2) {
        out_stages[count++] = design_second_order_cut(is_high_pass, w0, user_q);
        return count;
    }

    if (order % 2 == 1) {
        out_stages[count++] = design_first_order_cut(is_high_pass, w0);
    }

    const int biquad_count = order / 2;
    const double q_scale = user_q * M_SQRT2;
    for (int k = 0; k < biquad_count; ++k) {
        const double pole_angle = ((2.0 * k + 1.0) * M_PI) / (2.0 * order);
        double q_stage = 1.0 / (2.0 * sin(pole_angle));
        if (k == 0) {
            q_stage = clamp_d(q_stage * q_scale, SYSEQ_MIN_Q, SYSEQ_MAX_Q);
        }
        out_stages[count++] = design_second_order_cut(is_high_pass, w0, q_stage);
    }
    return count;
}

static uint32_t design_shelf_cascade(bool is_high_shelf, SysEQSlope slope, double w0, double user_q, double gain_db, BiquadCoeffs *out_stages) {
    if (fabs(gain_db) < 1e-6) {
        out_stages[0] = make_identity_biquad();
        return 1;
    }

    const int order = (int)slope;
    if (order == 1) {
        out_stages[0] = design_first_order_shelf(is_high_shelf, w0, gain_db);
        return 1;
    }
    if (order == 2) {
        out_stages[0] = design_second_order_shelf(is_high_shelf, w0, user_q, gain_db);
        return 1;
    }

    const bool has_first_order = (order % 2 == 1);
    const int biquad_count = order / 2;
    const int total_sections = biquad_count + (has_first_order ? 1 : 0);
    const double gain_per_stage = gain_db / (double)total_sections;

    uint32_t count = 0;
    if (has_first_order) {
        out_stages[count++] = design_first_order_shelf(is_high_shelf, w0, gain_per_stage);
    }

    const double q_scale = user_q * M_SQRT2;
    for (int k = 0; k < biquad_count; ++k) {
        const double pole_angle = ((2.0 * k + 1.0) * M_PI) / (2.0 * order);
        double q_stage = 1.0 / (2.0 * sin(pole_angle));
        if (k == 0) {
            q_stage = clamp_d(q_stage * q_scale, SYSEQ_MIN_Q, SYSEQ_MAX_Q);
        }
        out_stages[count++] = design_second_order_shelf(is_high_shelf, w0, q_stage, gain_per_stage);
    }
    return count;
}

static uint32_t design_band_stages(SysEQBandParams band, double sample_rate, BiquadCoeffs *out_stages) {
    if (!band.enabled) {
        out_stages[0] = make_identity_biquad();
        return 0;
    }

    const double max_safe_freq = fmin(SYSEQ_MAX_FREQ_HZ, 0.49 * sample_rate);
    const double freq = clamp_d(band.frequency_hz, SYSEQ_MIN_FREQ_HZ, max_safe_freq);
    const double q = clamp_d(band.q, SYSEQ_MIN_Q, SYSEQ_MAX_Q);
    const double gain_db = clamp_d(band.gain_db, SYSEQ_MIN_GAIN_DB, SYSEQ_MAX_GAIN_DB);
    const double w0 = 2.0 * M_PI * freq / sample_rate;
    const double cos_w0 = cos(w0);
    const double sin_w0 = sin(w0);
    const double alpha = sin_w0 / (2.0 * q);

    switch (band.type) {
        case SYSEQ_FILTER_BELL: {
            if (fabs(gain_db) < 1e-6) {
                out_stages[0] = make_identity_biquad();
                return 1;
            }
            const double a = pow(10.0, gain_db * 0.025);
            out_stages[0] = normalize_biquad(
                1.0 + alpha * a,
                -2.0 * cos_w0,
                1.0 - alpha * a,
                1.0 + alpha / a,
                -2.0 * cos_w0,
                1.0 - alpha / a
            );
            return 1;
        }

        case SYSEQ_FILTER_LOW_SHELF:
            return design_shelf_cascade(false, band.slope, w0, q, gain_db, out_stages);

        case SYSEQ_FILTER_HIGH_SHELF:
            return design_shelf_cascade(true, band.slope, w0, q, gain_db, out_stages);

        case SYSEQ_FILTER_LOW_CUT:
            return design_cut_cascade(true, band.slope, w0, q, out_stages);

        case SYSEQ_FILTER_HIGH_CUT:
            return design_cut_cascade(false, band.slope, w0, q, out_stages);

        case SYSEQ_FILTER_NOTCH:
            out_stages[0] = normalize_biquad(
                1.0, -2.0 * cos_w0, 1.0,
                1.0 + alpha, -2.0 * cos_w0, 1.0 - alpha
            );
            return 1;

        case SYSEQ_FILTER_TILT_SHELF: {
            if (fabs(gain_db) < 1e-6) {
                out_stages[0] = make_identity_biquad();
                return 1;
            }
            // Shift a High Shelf of +gain_db down by gain_db/2 so pivot at f0 is 0 dB.
            BiquadCoeffs hs = design_second_order_shelf(true, w0, q, gain_db);
            const double inv_a = pow(10.0, -gain_db * 0.025);
            hs.b0 *= inv_a;
            hs.b1 *= inv_a;
            hs.b2 *= inv_a;
            out_stages[0] = hs;
            return 1;
        }

        default:
            out_stages[0] = make_identity_biquad();
            return 0;
    }
}

static inline double process_biquad(double x, const BiquadCoeffs *c, BiquadState *s) {
    const double y = c->b0 * x + s->z1;
    const double z1_next = c->b1 * x - c->a1 * y + s->z2;
    const double z2_next = c->b2 * x - c->a2 * y;
    s->z1 = flush_denormal(z1_next);
    s->z2 = flush_denormal(z2_next);
    return y;
}

static void update_smoothing_coeffs(SysEQEngine *engine) {
    const double sr = engine->sample_rate;
    engine->param_smooth_coeff = 1.0 - exp(-(double)SYSEQ_SMOOTH_BLOCK_FRAMES / (SYSEQ_PARAM_SMOOTH_TIME_SEC * sr));
    engine->gain_smooth_coeff = 1.0 - exp(-1.0 / (SYSEQ_GAIN_SMOOTH_TIME_SEC * sr));
}

static void clear_band_states(BandRuntime *rt) {
    memset(rt->state_l, 0, sizeof(rt->state_l));
    memset(rt->state_r, 0, sizeof(rt->state_r));
}

static bool params_close(const SysEQBandParams *a, const SysEQBandParams *b) {
    return fabs(a->frequency_hz - b->frequency_hz) < 1e-3 &&
           fabs(a->gain_db - b->gain_db) < 1e-4 &&
           fabs(a->q - b->q) < 1e-4;
}

static void apply_snapshot_on_audio_thread(SysEQEngine *engine, const SysEQSnapshot *snap) {
    if (fabs(snap->sample_rate - engine->sample_rate) > 0.5) {
        engine->sample_rate = snap->sample_rate;
        update_smoothing_coeffs(engine);
        for (uint32_t i = 0; i < SYSEQ_MAX_BANDS; ++i) {
            if (engine->bands[i].active) {
                engine->bands[i].stage_count = design_band_stages(
                    engine->bands[i].current,
                    engine->sample_rate,
                    engine->bands[i].stages
                );
            }
        }
    }

    const uint32_t new_count = snap->band_count <= SYSEQ_MAX_BANDS ? snap->band_count : SYSEQ_MAX_BANDS;

    for (uint32_t i = 0; i < new_count; ++i) {
        const SysEQBandParams target = snap->bands[i];
        BandRuntime *rt = &engine->bands[i];

        const bool topology_changed = !rt->active ||
                                      rt->target.enabled != target.enabled ||
                                      rt->target.type != target.type ||
                                      rt->target.slope != target.slope ||
                                      rt->target.channel_mode != target.channel_mode;

        rt->target = target;
        rt->active = target.enabled;

        if (topology_changed) {
            rt->current = target;
            rt->smoothing = false;
            clear_band_states(rt);
            rt->stage_count = design_band_stages(rt->current, engine->sample_rate, rt->stages);
        } else if (!params_close(&rt->current, &rt->target)) {
            rt->smoothing = true;
        }
    }

    for (uint32_t i = new_count; i < SYSEQ_MAX_BANDS; ++i) {
        if (engine->bands[i].active) {
            engine->bands[i].active = false;
            engine->bands[i].smoothing = false;
            engine->bands[i].stage_count = 0;
            clear_band_states(&engine->bands[i]);
        }
    }

    engine->band_count = new_count;
    engine->target_preamp_linear = db_to_linear(clamp_d(snap->global.preamp_db, SYSEQ_MIN_PREAMP_DB, SYSEQ_MAX_PREAMP_DB));
    engine->target_wet_mix = snap->global.bypassed ? 0.0 : 1.0;
    engine->applied_version = snap->version;
}

static void poll_control_snapshot(SysEQEngine *engine) {
    const uint32_t shared = atomic_load_explicit(&engine->shared_slot, memory_order_acquire);
    if ((shared & SYSEQ_DIRTY_BIT) != 0u) {
        const uint32_t prev = atomic_exchange_explicit(
            &engine->shared_slot,
            engine->reader_slot,
            memory_order_acq_rel
        );
        engine->reader_slot = prev & SYSEQ_INDEX_MASK;
        const SysEQSnapshot *snap = &engine->slots[engine->reader_slot];
        if (snap->version != engine->applied_version) {
            apply_snapshot_on_audio_thread(engine, snap);
        }
    }
}

static void step_band_smoothing(SysEQEngine *engine) {
    const double k = engine->param_smooth_coeff;
    for (uint32_t i = 0; i < engine->band_count; ++i) {
        BandRuntime *rt = &engine->bands[i];
        if (!rt->active || !rt->smoothing) {
            continue;
        }

        // Smooth frequency in log space for musical sweeps
        const double log_curr = log(rt->current.frequency_hz);
        const double log_targ = log(rt->target.frequency_hz);
        rt->current.frequency_hz = exp(log_curr + k * (log_targ - log_curr));
        rt->current.gain_db += k * (rt->target.gain_db - rt->current.gain_db);
        rt->current.q += k * (rt->target.q - rt->current.q);

        if (params_close(&rt->current, &rt->target)) {
            rt->current = rt->target;
            rt->smoothing = false;
        }

        rt->stage_count = design_band_stages(rt->current, engine->sample_rate, rt->stages);
    }
}

static inline void process_sample_pair(SysEQEngine *engine, double dry_l, double dry_r, double *out_l, double *out_r) {
    engine->current_preamp_linear += engine->gain_smooth_coeff * (engine->target_preamp_linear - engine->current_preamp_linear);
    engine->current_wet_mix += engine->gain_smooth_coeff * (engine->target_wet_mix - engine->current_wet_mix);

    double wet_l = dry_l * engine->current_preamp_linear;
    double wet_r = dry_r * engine->current_preamp_linear;

    if (engine->current_wet_mix > 1e-7) {
        for (uint32_t b = 0; b < engine->band_count; ++b) {
            BandRuntime *rt = &engine->bands[b];
            if (!rt->active || rt->stage_count == 0) {
                continue;
            }

            const bool do_left = (rt->current.channel_mode != SYSEQ_CHANNEL_RIGHT);
            const bool do_right = (rt->current.channel_mode != SYSEQ_CHANNEL_LEFT);

            for (uint32_t s = 0; s < rt->stage_count; ++s) {
                const BiquadCoeffs *c = &rt->stages[s];
                if (do_left) {
                    wet_l = process_biquad(wet_l, c, &rt->state_l[s]);
                }
                if (do_right) {
                    wet_r = process_biquad(wet_r, c, &rt->state_r[s]);
                }
            }
        }
    }

    const double mix = engine->current_wet_mix;
    *out_l = dry_l + mix * (wet_l - dry_l);
    *out_r = dry_r + mix * (wet_r - dry_r);
}

SysEQBandParams syseq_default_band_params(void) {
    SysEQBandParams p;
    p.enabled = true;
    p.type = SYSEQ_FILTER_BELL;
    p.frequency_hz = 1000.0;
    p.gain_db = 0.0;
    p.q = 1.0;
    p.slope = SYSEQ_SLOPE_12_DB;
    p.channel_mode = SYSEQ_CHANNEL_STEREO;
    return p;
}

SysEQEngine *syseq_engine_create(double sample_rate) {
    SysEQEngine *engine = (SysEQEngine *)calloc(1, sizeof(SysEQEngine));
    if (!engine) {
        return NULL;
    }

    const double safe_sr = sample_rate > 1000.0 ? sample_rate : 48000.0;
    engine->sample_rate = safe_sr;
    engine->current_preamp_linear = 1.0;
    engine->target_preamp_linear = 1.0;
    engine->current_wet_mix = 1.0;
    engine->target_wet_mix = 1.0;
    update_smoothing_coeffs(engine);

    for (int i = 0; i < 3; ++i) {
        engine->slots[i].sample_rate = safe_sr;
        engine->slots[i].global.bypassed = false;
        engine->slots[i].global.preamp_db = 0.0;
    }
    engine->latest_published = engine->slots[0];

    engine->reader_slot = 0;
    engine->writer_slot = 1;
    atomic_init(&engine->shared_slot, 2u);
    pthread_mutex_init(&engine->writer_mutex, NULL);
    engine->next_version = 1;
    engine->applied_version = 0;

    return engine;
}

void syseq_engine_destroy(SysEQEngine *engine) {
    if (!engine) {
        return;
    }
    pthread_mutex_destroy(&engine->writer_mutex);
    free(engine);
}

void syseq_engine_reset(SysEQEngine *engine) {
    if (!engine) {
        return;
    }
    for (uint32_t i = 0; i < SYSEQ_MAX_BANDS; ++i) {
        clear_band_states(&engine->bands[i]);
    }
}

static void publish_snapshot(SysEQEngine *engine, const SysEQSnapshot *draft) {
    engine->latest_published = *draft;
    engine->latest_published.version = engine->next_version++;

    SysEQSnapshot *slot = &engine->slots[engine->writer_slot];
    *slot = engine->latest_published;

    const uint32_t prev = atomic_exchange_explicit(
        &engine->shared_slot,
        engine->writer_slot | SYSEQ_DIRTY_BIT,
        memory_order_acq_rel
    );
    engine->writer_slot = prev & SYSEQ_INDEX_MASK;
}

void syseq_engine_set_sample_rate(SysEQEngine *engine, double sample_rate) {
    if (!engine || sample_rate <= 1000.0) {
        return;
    }
    pthread_mutex_lock(&engine->writer_mutex);
    SysEQSnapshot draft = engine->latest_published;
    draft.sample_rate = sample_rate;
    publish_snapshot(engine, &draft);
    pthread_mutex_unlock(&engine->writer_mutex);
}

void syseq_engine_update_params(
    SysEQEngine *engine,
    const SysEQBandParams *bands,
    uint32_t band_count,
    SysEQGlobalParams global
) {
    if (!engine) {
        return;
    }
    pthread_mutex_lock(&engine->writer_mutex);

    SysEQSnapshot draft;
    memset(&draft, 0, sizeof(draft));
    draft.sample_rate = engine->latest_published.sample_rate > 1000.0
        ? engine->latest_published.sample_rate
        : engine->sample_rate;

    const uint32_t clamped_count = (bands && band_count > 0)
        ? (band_count <= SYSEQ_MAX_BANDS ? band_count : SYSEQ_MAX_BANDS)
        : 0;

    for (uint32_t i = 0; i < clamped_count; ++i) {
        draft.bands[i] = sanitize_band(bands[i]);
    }
    draft.band_count = clamped_count;
    draft.global.bypassed = global.bypassed;
    draft.global.preamp_db = clamp_d(global.preamp_db, SYSEQ_MIN_PREAMP_DB, SYSEQ_MAX_PREAMP_DB);

    publish_snapshot(engine, &draft);
    pthread_mutex_unlock(&engine->writer_mutex);
}

static inline void process_stereo_strided(
    SysEQEngine *engine,
    float *left,
    float *right,
    uint32_t stride,
    uint32_t frame_count
) {
    if (!engine || !left || !right || frame_count == 0) {
        return;
    }

    poll_control_snapshot(engine);

    uint32_t remaining = frame_count;
    uint32_t offset = 0;
    while (remaining > 0) {
        const uint32_t chunk = remaining > SYSEQ_SMOOTH_BLOCK_FRAMES ? SYSEQ_SMOOTH_BLOCK_FRAMES : remaining;
        step_band_smoothing(engine);

        for (uint32_t i = 0; i < chunk; ++i) {
            const uint32_t idx = (offset + i) * stride;
            double out_l = 0.0;
            double out_r = 0.0;
            process_sample_pair(engine, (double)left[idx], (double)right[idx], &out_l, &out_r);
            left[idx] = (float)out_l;
            right[idx] = (float)out_r;
        }

        offset += chunk;
        remaining -= chunk;
    }
}

void syseq_engine_process_stereo(
    SysEQEngine *engine,
    float *left,
    float *right,
    uint32_t frame_count
) {
    process_stereo_strided(engine, left, right, 1u, frame_count);
}

void syseq_engine_process_interleaved_stereo(
    SysEQEngine *engine,
    float *interleaved_lr,
    uint32_t frame_count
) {
    if (!interleaved_lr) {
        return;
    }
    process_stereo_strided(engine, interleaved_lr, interleaved_lr + 1, 2u, frame_count);
}

static double biquad_magnitude_squared(const BiquadCoeffs *c, double phi) {
    const double sum_b = c->b0 + c->b1 + c->b2;
    const double sum_a = 1.0 + c->a1 + c->a2;

    const double num = sum_b * sum_b
        - 4.0 * (c->b0 * c->b1 + 4.0 * c->b0 * c->b2 + c->b1 * c->b2) * phi
        + 16.0 * c->b0 * c->b2 * phi * phi;

    const double den = sum_a * sum_a
        - 4.0 * (c->a1 + 4.0 * c->a2 + c->a1 * c->a2) * phi
        + 16.0 * c->a2 * phi * phi;

    if (den <= 1e-30) {
        return 1.0;
    }
    return num <= 1e-30 ? 1e-30 : (num / den);
}

void syseq_compute_magnitude_response(
    const SysEQBandParams *bands,
    uint32_t band_count,
    SysEQGlobalParams global,
    double sample_rate,
    const double *frequencies_hz,
    double *out_magnitudes_db,
    uint32_t point_count
) {
    if (!frequencies_hz || !out_magnitudes_db || point_count == 0) {
        return;
    }

    const double safe_sr = sample_rate > 1000.0 ? sample_rate : 48000.0;
    if (global.bypassed) {
        for (uint32_t p = 0; p < point_count; ++p) {
            out_magnitudes_db[p] = 0.0;
        }
        return;
    }

    BiquadCoeffs all_stages[SYSEQ_MAX_BANDS][SYSEQ_MAX_STAGES];
    uint32_t stage_counts[SYSEQ_MAX_BANDS];
    const uint32_t count = (bands && band_count > 0)
        ? (band_count <= SYSEQ_MAX_BANDS ? band_count : SYSEQ_MAX_BANDS)
        : 0;

    for (uint32_t b = 0; b < count; ++b) {
        const SysEQBandParams clean = sanitize_band(bands[b]);
        stage_counts[b] = design_band_stages(clean, safe_sr, all_stages[b]);
    }

    const double preamp_db = clamp_d(global.preamp_db, SYSEQ_MIN_PREAMP_DB, SYSEQ_MAX_PREAMP_DB);

    for (uint32_t p = 0; p < point_count; ++p) {
        const double f = clamp_d(frequencies_hz[p], 1.0, 0.499 * safe_sr);
        const double half_w = M_PI * f / safe_sr;
        const double sin_hw = sin(half_w);
        const double phi = sin_hw * sin_hw;

        double total_mag_sq = 1.0;
        for (uint32_t b = 0; b < count; ++b) {
            for (uint32_t s = 0; s < stage_counts[b]; ++s) {
                total_mag_sq *= biquad_magnitude_squared(&all_stages[b][s], phi);
            }
        }
        out_magnitudes_db[p] = preamp_db + 10.0 * log10(total_mag_sq);
    }
}

void syseq_compute_band_magnitude_response(
    SysEQBandParams band,
    double sample_rate,
    const double *frequencies_hz,
    double *out_magnitudes_db,
    uint32_t point_count
) {
    SysEQGlobalParams neutral = {false, 0.0};
    syseq_compute_magnitude_response(&band, 1, neutral, sample_rate, frequencies_hz, out_magnitudes_db, point_count);
}
