#include "SysEQDSP.h"

#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

#ifndef M_SQRT2
#define M_SQRT2 1.41421356237309504880
#endif

#define SYSEQ_MIN_FREQ_HZ 20.0
#define SYSEQ_MAX_FREQ_HZ 20000.0
#define SYSEQ_MIN_GAIN_DB -30.0
#define SYSEQ_MAX_GAIN_DB 30.0
#define SYSEQ_MIN_PREAMP_DB -24.0
#define SYSEQ_MAX_PREAMP_DB 24.0
#define SYSEQ_MIN_Q 0.025
#define SYSEQ_MAX_Q 40.0
#define SYSEQ_INTERNAL_MAX_Q 150.0
#define SYSEQ_RUNTIME_SLOTS (SYSEQ_MAX_BANDS * 2)
#define SYSEQ_SMOOTH_BLOCK_FRAMES 16
#define SYSEQ_PARAM_SMOOTH_TIME_SEC 0.015
#define SYSEQ_GAIN_SMOOTH_TIME_SEC 0.008
#define SYSEQ_MIX_RAMP_TIME_SEC 0.005
#define SYSEQ_DIRTY_BIT 0x4u
#define SYSEQ_INDEX_MASK 0x3u
#define SYSEQ_OVERSAMPLE_THRESHOLD_HZ 88200.0
#define SYSEQ_OS_BRANCH_STAGES 5

/// Elliptic polyphase IIR half-band allpass coefficients (order 21 = 5+5 1st-order allpass stages,
/// transition bandwidth 0.03 * fs_2x):
/// - Passband flat (< 1e-10 dB ripple) up to 20.73 kHz @ 44.1 kHz and 22.56 kHz @ 48 kHz
/// - Stopband attenuation -114.1 dB per stage (-228 dB round-trip)
/// - Minimum-phase IIR (0 buffering latency, ~4 samples impulse peak)
static const double kHalfBandC0[SYSEQ_OS_BRANCH_STAGES] = {
    0.031327113221688414,
    0.24130607206862273,
    0.51460710485232020,
    0.73900996936994756,
    0.89951280359686170
};

static const double kHalfBandC1[SYSEQ_OS_BRANCH_STAGES] = {
    0.11795078693713304,
    0.37952613508816274,
    0.63572998702893679,
    0.82556224488475549,
    0.96672508776087929
};

typedef struct {
    double up0[SYSEQ_OS_BRANCH_STAGES];
    double up1[SYSEQ_OS_BRANCH_STAGES];
    double dn0[SYSEQ_OS_BRANCH_STAGES];
    double dn1[SYSEQ_OS_BRANCH_STAGES];
} HalfBandOversampler;

/// Cytomic Linear Trapezoidal Integrated State Variable Filter (TPT SVF) stage.
/// Executes Vicanek (2016) analog-matched zero-latency transfer functions while
/// remaining bounded and artifact-free under rapid high-Q parameter sweeps.
typedef struct {
    double g;
    double k;
    double a1, a2, a3;
    double m0, m1, m2;
    bool is_first_order;
    bool is_identity;
} SVFStage;

typedef struct {
    double ic1eq;
    double ic2eq;
} SVFState;

typedef struct {
    SysEQBandParams bands[SYSEQ_MAX_BANDS];
    uint32_t band_count;
    SysEQGlobalParams global;
    double sample_rate;
    uint64_t version;
} SysEQSnapshot;

typedef struct {
    bool in_use;
    bool pending_retire;
    bool has_pending_topology;
    bool states_cleared;
    bool smoothing;
    uint64_t slot_key;

    SysEQBandParams current;
    SysEQBandParams target;

    SVFStage stages[SYSEQ_MAX_STAGES];
    uint32_t stage_count;
    SVFState state_l[SYSEQ_MAX_STAGES];
    SVFState state_r[SYSEQ_MAX_STAGES];

    double current_mix;
    double target_mix;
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

    // Lock-free reset request (control -> audio)
    _Atomic uint64_t reset_requested_gen;
    uint64_t reset_applied_gen;

    // Audio-thread-only runtime state
    double sample_rate;
    double processing_sample_rate;
    bool oversample_2x;
    double param_smooth_coeff;
    double gain_smooth_coeff;
    double mix_ramp_step;

    HalfBandOversampler os_l;
    HalfBandOversampler os_r;

    BandRuntime bands[SYSEQ_RUNTIME_SLOTS];

    double current_preamp_linear;
    double target_preamp_linear;
    double current_wet_mix;
    double target_wet_mix;
    bool states_cleared_for_bypass;
};

static inline bool should_oversample(double sample_rate) {
    return isfinite(sample_rate) && sample_rate > 1000.0 && sample_rate < SYSEQ_OVERSAMPLE_THRESHOLD_HZ;
}

static inline double effective_processing_sample_rate(double sample_rate) {
    return should_oversample(sample_rate) ? (sample_rate * 2.0) : sample_rate;
}

static inline double sanitize_finite(double value, double fallback) {
    return isfinite(value) ? value : fallback;
}

static inline double clamp_d(double value, double min_val, double max_val) {
    if (isnan(value)) return min_val;
    if (value < min_val) return min_val;
    if (value > max_val) return max_val;
    return value;
}

static inline double db_to_linear(double db) {
    return pow(10.0, db * 0.05);
}

static inline double flush_denormal(double v) {
    if (!isfinite(v) || fabs(v) < 1e-18) {
        return 0.0;
    }
    return v;
}

static SysEQBandParams sanitize_band(SysEQBandParams band) {
    band.frequency_hz = clamp_d(sanitize_finite(band.frequency_hz, 1000.0), SYSEQ_MIN_FREQ_HZ, SYSEQ_MAX_FREQ_HZ);
    band.gain_db = clamp_d(sanitize_finite(band.gain_db, 0.0), SYSEQ_MIN_GAIN_DB, SYSEQ_MAX_GAIN_DB);
    band.q = clamp_d(sanitize_finite(band.q, 1.0), SYSEQ_MIN_Q, SYSEQ_MAX_Q);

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

static SVFStage make_identity_stage(void) {
    SVFStage st;
    memset(&st, 0, sizeof(st));
    st.g = 1.0;
    st.k = 1.0;
    st.m0 = 1.0;
    st.is_identity = true;
    return st;
}

static SVFStage make_first_order_stage(double g, double m0, double m1) {
    SVFStage st;
    memset(&st, 0, sizeof(st));
    st.g = g;
    st.a1 = g / (1.0 + g);
    st.m0 = m0;
    st.m1 = m1;
    st.is_first_order = true;
    st.is_identity = false;
    return st;
}

static SVFStage make_second_order_stage(double g, double k, double m0, double m1, double m2) {
    SVFStage st;
    memset(&st, 0, sizeof(st));
    st.g = g;
    st.k = k;
    st.a1 = 1.0 / (1.0 + g * (g + k));
    st.a2 = g * st.a1;
    st.a3 = g * st.a2;
    st.m0 = m0;
    st.m1 = m1;
    st.m2 = m2;
    st.is_first_order = false;
    st.is_identity = false;
    return st;
}

/// Converts a stable 1st-order digital transfer function (b0 + b1*z^-1) / (1 + a1*z^-1)
/// into an algebraically identical Cytomic TPT SVF 1st-order stage.
static SVFStage biquad1_to_svf(double b0, double b1, double a1) {
    const double den_m = 1.0 - a1;
    const double den_p = 1.0 + a1;
    if (den_m <= 1e-15 || den_p <= 1e-15) {
        return make_identity_stage();
    }
    const double g = den_p / den_m;
    const double m0 = (b0 - b1) / den_m;
    const double m1 = (b0 + b1) / den_p - m0;
    if (!isfinite(g) || g <= 1e-15 || !isfinite(m0) || !isfinite(m1)) {
        return make_identity_stage();
    }
    return make_first_order_stage(g, m0, m1);
}

/// Converts a stable 2nd-order digital transfer function
/// (b0 + b1*z^-1 + b2*z^-2) / (1 + a1*z^-1 + a2*z^-2)
/// into an algebraically identical Cytomic TPT SVF 2nd-order stage.
static SVFStage biquad2_to_svf(double b0, double b1, double b2, double a1, double a2) {
    const double sum_a = 1.0 + a1 + a2;
    const double alt_a = 1.0 - a1 + a2;
    const double one_minus_a2 = 1.0 - a2;
    if (sum_a <= 1e-15 || alt_a <= 1e-15 || one_minus_a2 <= 1e-15) {
        return make_identity_stage();
    }
    const double prod = sum_a * alt_a;
    const double g = sqrt(sum_a / alt_a);
    const double k = (2.0 * one_minus_a2) / sqrt(prod);
    const double m0 = (b0 - b1 + b2) / alt_a;
    const double m2 = (b0 + b1 + b2) / sum_a - m0;
    const double m1 = (2.0 * (b0 - b2)) / (g * alt_a) - k * m0;
    if (!isfinite(g) || g <= 1e-15 || !isfinite(k) || k <= 1e-15 ||
        !isfinite(m0) || !isfinite(m1) || !isfinite(m2)) {
        return make_identity_stage();
    }
    return make_second_order_stage(g, k, m0, m1, m2);
}

/// Inverts a minimum-phase biquad transfer function: H_inv(z) = 1 / H(z).
static bool invert_biquad(double *b0, double *b1, double *b2, double *a1, double *a2) {
    if (!isfinite(*b0) || fabs(*b0) <= 1e-15) {
        return false;
    }
    const double inv = 1.0 / (*b0);
    const double nb0 = inv;
    const double nb1 = (*a1) * inv;
    const double nb2 = (*a2) * inv;
    const double na1 = (*b1) * inv;
    const double na2 = (*b2) * inv;
    *b0 = nb0;
    *b1 = nb1;
    *b2 = nb2;
    *a1 = na1;
    *a2 = na2;
    return true;
}

/// Vicanek (2016) impulse-invariant pole placement for analog prototype poles at (w0, Q).
/// Uses overflow-free exponentials for overdamped poles (q > 1).
static void vicanek_poles(double w0, double q_factor, double *out_a1, double *out_a2) {
    const double q = 0.5 / q_factor;
    const double e = exp(-q * w0);
    if (q <= 1.0) {
        const double d = sqrt(fmax(0.0, 1.0 - q * q)) * w0;
        *out_a1 = -2.0 * e * cos(d);
    } else {
        const double r = sqrt(fmax(0.0, q * q - 1.0));
        const double p1 = exp(-w0 / (q + r));
        const double p2 = exp(-(q + r) * w0);
        *out_a1 = -(p1 + p2);
    }
    *out_a2 = e * e;
}

/// Vicanek (2016) matched 1st-order Low Pass / High Pass filter (Zero Latency, no Nyquist cramping).
static SVFStage design_first_order_cut(bool is_high_pass, double w0) {
    if (w0 < 1e-4) {
        const double g0 = tan(0.5 * w0);
        return is_high_pass ? make_first_order_stage(g0, 1.0, -1.0)
                            : make_first_order_stage(g0, 0.0, 1.0);
    }

    const double a1 = -exp(-w0);
    const double A0 = (1.0 + a1) * (1.0 + a1);
    const double A1 = (1.0 - a1) * (1.0 - a1);
    const double s = sin(0.5 * w0);
    const double phi1 = s * s;
    const double phi0 = 1.0 - phi1;
    const double D_w0 = A0 * phi0 + A1 * phi1;

    if (is_high_pass) {
        const double b0 = sqrt(fmax(0.5 * D_w0 / (4.0 * phi1), 0.0));
        return biquad1_to_svf(b0, -b0, a1);
    }

    const double B0 = A0;
    const double B1 = fmax((0.5 * D_w0 - B0 * phi0) / phi1, 0.0);
    const double sB0 = sqrt(B0);
    const double sB1 = sqrt(B1);
    const double b0 = 0.5 * (sB0 + sB1);
    const double b1 = 0.5 * (sB0 - sB1);
    return biquad1_to_svf(b0, b1, a1);
}

/// Vicanek (2016) matched 2nd-order Low Pass (b2 = 0) / High Pass filter (Zero Latency).
static SVFStage design_second_order_cut(bool is_high_pass, double w0, double q) {
    if (w0 < 1e-4) {
        const double g0 = tan(0.5 * w0);
        const double k = 1.0 / q;
        return is_high_pass ? make_second_order_stage(g0, k, 1.0, -k, -1.0)
                            : make_second_order_stage(g0, k, 0.0, 0.0, 1.0);
    }

    double a1 = 0.0, a2 = 0.0;
    vicanek_poles(w0, q, &a1, &a2);

    const double A0 = (1.0 + a1 + a2) * (1.0 + a1 + a2);
    const double A1 = (1.0 - a1 + a2) * (1.0 - a1 + a2);
    const double A2 = -4.0 * a2;
    const double s = sin(0.5 * w0);
    const double phi1 = s * s;
    const double phi0 = 1.0 - phi1;
    const double phi2 = 4.0 * phi0 * phi1;
    const double D_w0 = A0 * phi0 + A1 * phi1 + A2 * phi2;

    if (is_high_pass) {
        const double b = q * sqrt(fmax(D_w0, 0.0)) / (4.0 * phi1);
        return biquad2_to_svf(b, -2.0 * b, b, a1, a2);
    }

    const double B0 = A0;
    const double R1 = D_w0 * q * q;
    const double B1 = fmax((R1 - B0 * phi0) / phi1, 0.0);
    const double sB0 = sqrt(B0);
    const double sB1 = sqrt(B1);
    const double b0 = 0.5 * (sB0 + sB1);
    const double b1 = 0.5 * (sB0 - sB1);
    return biquad2_to_svf(b0, b1, 0.0, a1, a2);
}

/// Exact 3-point analog-matched 1st-order Shelf (DC, f0 midpoint, and Nyquist).
static SVFStage design_first_order_shelf(bool is_high_shelf, double w0, double gain_db) {
    if (fabs(gain_db) < 1e-6) {
        return make_identity_stage();
    }
    const double a = pow(10.0, gain_db * 0.025);
    const double a_sq = a * a;
    const double t = tan(0.5 * w0);
    const double r = M_PI / w0;
    const double r2 = r * r;
    const double r2_minus_1 = fmax(r2 - 1.0, 1e-18);

    if (is_high_shelf) {
        const double gn = (a_sq * (1.0 + a_sq * r2)) / (a_sq + r2);
        const double g = t * a * sqrt(r2_minus_1 / (a_sq + r2));
        const double m0 = sqrt(fmax(gn, 1e-30));
        return make_first_order_stage(g, m0, 1.0 - m0);
    } else {
        const double gn = (a_sq * (a_sq + r2)) / (1.0 + a_sq * r2);
        const double g = t * sqrt(r2_minus_1 / (1.0 + a_sq * r2));
        const double m0 = sqrt(fmax(gn, 1e-30));
        return make_first_order_stage(g, m0, a_sq - m0);
    }
}

/// Dual pole-below-w0 Vicanek matched 2nd-order Shelf (exact boost/cut inversion symmetry).
static SVFStage design_second_order_shelf(bool is_high_shelf, double w0, double q, double gain_db) {
    if (fabs(gain_db) < 1e-6) {
        return make_identity_stage();
    }
    if (w0 < 1e-4) {
        const double g0 = tan(0.5 * w0);
        const double a = pow(10.0, gain_db * 0.025);
        const double sqrt_a = sqrt(a);
        const double a_sq = a * a;
        const double k = 1.0 / q;
        if (is_high_shelf) {
            return make_second_order_stage(g0 * sqrt_a, k, a_sq, k * (1.0 - a) * a, 1.0 - a_sq);
        } else {
            return make_second_order_stage(g0 / sqrt_a, k, 1.0, k * (a - 1.0), a_sq - 1.0);
        }
    }

    // Design the side whose pole frequency wp < w0 (HS cut or LS boost) so poles never alias past Nyquist,
    // then invert for the opposite gain sign for exact boost/cut duality.
    const bool invert = (is_high_shelf && gain_db > 0.0) || (!is_high_shelf && gain_db < 0.0);
    const double gdb_design = invert ? -gain_db : gain_db;
    const double a = pow(10.0, gdb_design * 0.025);
    const double sqrt_a = sqrt(a);
    const double a_sq = a * a;

    const double wp = is_high_shelf ? (w0 * sqrt_a) : (w0 / sqrt_a);
    double a1 = 0.0, a2 = 0.0;
    vicanek_poles(wp, q, &a1, &a2);

    const double A0 = (1.0 + a1 + a2) * (1.0 + a1 + a2);
    const double A1 = (1.0 - a1 + a2) * (1.0 - a1 + a2);
    const double A2 = -4.0 * a2;

    const double s = sin(0.5 * w0);
    const double phi1 = s * s;
    const double phi0 = 1.0 - phi1;
    const double phi2 = 4.0 * phi0 * phi1;

    const double r = M_PI / w0;
    const double r2 = r * r;
    const double mid_term = (a * r2) / (q * q);
    double num_nyq = 0.0;
    double den_nyq = 0.0;
    double B0 = 0.0;
    if (is_high_shelf) {
        const double t_num = 1.0 - a * r2;
        const double t_den = a - r2;
        num_nyq = a_sq * (t_num * t_num + mid_term);
        den_nyq = t_den * t_den + mid_term;
        B0 = A0;
    } else {
        const double t_num = a - r2;
        const double t_den = 1.0 - a * r2;
        num_nyq = a_sq * (t_num * t_num + mid_term);
        den_nyq = t_den * t_den + mid_term;
        B0 = A0 * a_sq * a_sq;
    }

    const double B1 = A1 * (num_nyq / fmax(den_nyq, 1e-30));
    const double D_w0 = A0 * phi0 + A1 * phi1 + A2 * phi2;
    const double B2 = (a_sq * D_w0 - B0 * phi0 - B1 * phi1) / phi2;

    const double sB0 = sqrt(fmax(B0, 0.0));
    const double sB1 = sqrt(fmax(B1, 0.0));
    const double W = 0.5 * (sB0 + sB1);
    const double disc = sqrt(fmax(W * W + B2, 0.0));

    double b0 = 0.5 * (W + disc);
    double b1 = 0.5 * (sB0 - sB1);
    double b2 = 0.5 * (W - disc);

    if (invert && !invert_biquad(&b0, &b1, &b2, &a1, &a2)) {
        return make_identity_stage();
    }
    return biquad2_to_svf(b0, b1, b2, a1, a2);
}

/// Dual boost/cut Vicanek (2016) matched Bell (Peaking) filter (Zero Latency).
static SVFStage design_matched_bell(double w0, double q, double gain_db) {
    if (fabs(gain_db) < 1e-6) {
        return make_identity_stage();
    }
    if (w0 < 1e-4) {
        const double g0 = tan(0.5 * w0);
        const double a = pow(10.0, gain_db * 0.025);
        const double k = 1.0 / (q * a);
        return make_second_order_stage(g0, k, 1.0, k * (a * a - 1.0), 0.0);
    }

    const bool is_cut = gain_db < 0.0;
    const double g_pos = fabs(gain_db);
    const double G = pow(10.0, g_pos * 0.05);
    const double A = sqrt(G);

    double a1 = 0.0, a2 = 0.0;
    vicanek_poles(w0, q * A, &a1, &a2);

    const double A0 = (1.0 + a1 + a2) * (1.0 + a1 + a2);
    const double A1 = (1.0 - a1 + a2) * (1.0 - a1 + a2);
    const double A2 = -4.0 * a2;

    const double s = sin(0.5 * w0);
    const double phi1 = s * s;
    const double phi0 = 1.0 - phi1;
    const double phi2 = 4.0 * phi0 * phi1;

    const double r = M_PI / w0;
    const double u = 1.0 - r * r;
    const double u2 = u * u;
    const double num_nyq = u2 + (A * r / q) * (A * r / q);
    const double den_nyq = u2 + (r / (A * q)) * (r / (A * q));

    const double B0 = A0;
    const double B1 = A1 * (num_nyq / fmax(den_nyq, 1e-30));
    const double D_w0 = A0 * phi0 + A1 * phi1 + A2 * phi2;
    const double B2 = (G * G * D_w0 - B0 * phi0 - B1 * phi1) / phi2;

    const double sB0 = sqrt(fmax(B0, 0.0));
    const double sB1 = sqrt(fmax(B1, 0.0));
    const double W = 0.5 * (sB0 + sB1);
    const double disc = sqrt(fmax(W * W + B2, 0.0));

    double b0 = 0.5 * (W + disc);
    double b1 = 0.5 * (sB0 - sB1);
    double b2 = 0.5 * (W - disc);

    if (is_cut && !invert_biquad(&b0, &b1, &b2, &a1, &a2)) {
        return make_identity_stage();
    }
    return biquad2_to_svf(b0, b1, b2, a1, a2);
}

/// Designs a multi-stage Butterworth cascade for High Pass / Low Pass filters (6..48 dB/oct).
static uint32_t design_cut_cascade(bool is_high_pass, SysEQSlope slope, double w0, double user_q, SVFStage *out_stages) {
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
            q_stage = clamp_d(q_stage * q_scale, SYSEQ_MIN_Q, SYSEQ_INTERNAL_MAX_Q);
        }
        out_stages[count++] = design_second_order_cut(is_high_pass, w0, q_stage);
    }
    return count;
}

/// Designs a maximally-flat Butterworth shelf cascade (6..48 dB/oct).
/// Distributes gain proportionally to each section's order (G/N for 1st-order, 2G/N for 2nd-order)
/// so both even and odd (18 dB/oct) orders share a common pole/zero radius r = G^(1/(2N)).
static uint32_t design_shelf_cascade(bool is_high_shelf, SysEQSlope slope, double w0, double user_q, double gain_db, SVFStage *out_stages) {
    if (fabs(gain_db) < 1e-6) {
        out_stages[0] = make_identity_stage();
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
    const double first_order_gain = gain_db / (double)order;
    const double biquad_gain = (2.0 * gain_db) / (double)order;

    uint32_t count = 0;
    if (has_first_order) {
        out_stages[count++] = design_first_order_shelf(is_high_shelf, w0, first_order_gain);
    }

    const double q_scale = user_q * M_SQRT2;
    for (int k = 0; k < biquad_count; ++k) {
        const double pole_angle = ((2.0 * k + 1.0) * M_PI) / (2.0 * order);
        double q_stage = 1.0 / (2.0 * sin(pole_angle));
        if (k == 0) {
            q_stage = clamp_d(q_stage * q_scale, SYSEQ_MIN_Q, SYSEQ_INTERNAL_MAX_Q);
        }
        out_stages[count++] = design_second_order_shelf(is_high_shelf, w0, q_stage, biquad_gain);
    }
    return count;
}

static uint32_t design_band_stages(SysEQBandParams band, double sample_rate, SVFStage *out_stages) {
    if (!band.enabled) {
        out_stages[0] = make_identity_stage();
        return 0;
    }

    const double max_safe_freq = fmin(SYSEQ_MAX_FREQ_HZ, 0.49 * sample_rate);
    const double freq = clamp_d(band.frequency_hz, SYSEQ_MIN_FREQ_HZ, max_safe_freq);
    const double q = clamp_d(band.q, SYSEQ_MIN_Q, SYSEQ_MAX_Q);
    const double gain_db = clamp_d(band.gain_db, SYSEQ_MIN_GAIN_DB, SYSEQ_MAX_GAIN_DB);
    const double w0 = 2.0 * M_PI * freq / sample_rate;

    switch (band.type) {
        case SYSEQ_FILTER_BELL:
            out_stages[0] = design_matched_bell(w0, q, gain_db);
            return 1;

        case SYSEQ_FILTER_LOW_SHELF:
            return design_shelf_cascade(false, band.slope, w0, q, gain_db, out_stages);

        case SYSEQ_FILTER_HIGH_SHELF:
            return design_shelf_cascade(true, band.slope, w0, q, gain_db, out_stages);

        case SYSEQ_FILTER_LOW_CUT:
            return design_cut_cascade(true, band.slope, w0, q, out_stages);

        case SYSEQ_FILTER_HIGH_CUT:
            return design_cut_cascade(false, band.slope, w0, q, out_stages);

        case SYSEQ_FILTER_NOTCH: {
            const double g0 = tan(0.5 * w0);
            const double k = 1.0 / q;
            out_stages[0] = make_second_order_stage(g0, k, 1.0, -k, 0.0);
            return 1;
        }

        case SYSEQ_FILTER_TILT_SHELF: {
            if (fabs(gain_db) < 1e-6) {
                out_stages[0] = make_identity_stage();
                return 1;
            }
            // Shift a matched High Shelf of +gain_db down by gain_db/2 so pivot at f0 is 0 dB.
            SVFStage hs = design_second_order_shelf(true, w0, q, gain_db);
            const double inv_a = pow(10.0, -gain_db * 0.025);
            hs.m0 *= inv_a;
            hs.m1 *= inv_a;
            hs.m2 *= inv_a;
            out_stages[0] = hs;
            return 1;
        }

        default:
            out_stages[0] = make_identity_stage();
            return 0;
    }
}

static inline double process_svf_stage(double x, const SVFStage *st, SVFState *s) {
    if (st->is_identity) {
        s->ic1eq = 0.0;
        s->ic2eq = 0.0;
        return x;
    }

    if (st->is_first_order) {
        const double v = (x - s->ic1eq) * st->a1;
        const double lp = v + s->ic1eq;
        const double ic1_next = lp + v;
        const double y = st->m0 * x + st->m1 * lp;
        if (!isfinite(y) || !isfinite(ic1_next)) {
            s->ic1eq = 0.0;
            s->ic2eq = 0.0;
            return 0.0;
        }
        s->ic1eq = flush_denormal(ic1_next);
        return y;
    }

    const double v3 = x - s->ic2eq;
    const double v1 = st->a1 * s->ic1eq + st->a2 * v3;
    const double v2 = s->ic2eq + st->a2 * s->ic1eq + st->a3 * v3;
    const double ic1_next = 2.0 * v1 - s->ic1eq;
    const double ic2_next = 2.0 * v2 - s->ic2eq;
    const double y = st->m0 * x + st->m1 * v1 + st->m2 * v2;

    if (!isfinite(y) || !isfinite(ic1_next) || !isfinite(ic2_next)) {
        s->ic1eq = 0.0;
        s->ic2eq = 0.0;
        return 0.0;
    }

    s->ic1eq = flush_denormal(ic1_next);
    s->ic2eq = flush_denormal(ic2_next);
    return y;
}

static inline double process_allpass_branch(double x, const double *coeffs, double *state) {
    double v = x;
    for (int i = 0; i < SYSEQ_OS_BRANCH_STAGES; ++i) {
        const double c = coeffs[i];
        const double y = c * v + state[i];
        state[i] = flush_denormal(v - c * y);
        v = y;
    }
    return v;
}

static inline void upsample_2x(HalfBandOversampler *os, double x, double *out_even, double *out_odd) {
    *out_even = process_allpass_branch(x, kHalfBandC0, os->up0);
    *out_odd = process_allpass_branch(x, kHalfBandC1, os->up1);
}

static inline double downsample_2x(HalfBandOversampler *os, double even_in, double odd_in) {
    const double b0 = process_allpass_branch(odd_in, kHalfBandC0, os->dn0);
    const double b1 = process_allpass_branch(even_in, kHalfBandC1, os->dn1);
    return 0.5 * (b0 + b1);
}

static void clear_oversampler_states(SysEQEngine *engine) {
    memset(&engine->os_l, 0, sizeof(engine->os_l));
    memset(&engine->os_r, 0, sizeof(engine->os_r));
}

static void update_smoothing_coeffs(SysEQEngine *engine) {
    const double base_sr = engine->sample_rate;
    const double proc_sr = engine->processing_sample_rate;
    engine->param_smooth_coeff = 1.0 - exp(-(double)SYSEQ_SMOOTH_BLOCK_FRAMES / (SYSEQ_PARAM_SMOOTH_TIME_SEC * base_sr));
    engine->gain_smooth_coeff = 1.0 - exp(-1.0 / (SYSEQ_GAIN_SMOOTH_TIME_SEC * proc_sr));
    const double ramp_samples = SYSEQ_MIX_RAMP_TIME_SEC * proc_sr;
    engine->mix_ramp_step = ramp_samples > 1.0 ? (1.0 / ramp_samples) : 1.0;
}

static void configure_engine_sample_rate(SysEQEngine *engine, double sample_rate) {
    engine->sample_rate = sample_rate;
    engine->oversample_2x = should_oversample(sample_rate);
    engine->processing_sample_rate = effective_processing_sample_rate(sample_rate);
    update_smoothing_coeffs(engine);
}

static void clear_band_states(BandRuntime *rt) {
    memset(rt->state_l, 0, sizeof(rt->state_l));
    memset(rt->state_r, 0, sizeof(rt->state_r));
    rt->states_cleared = true;
}

static void clear_unused_stage_states(BandRuntime *rt, uint32_t new_stage_count) {
    for (uint32_t s = new_stage_count; s < SYSEQ_MAX_STAGES; ++s) {
        rt->state_l[s].ic1eq = 0.0;
        rt->state_l[s].ic2eq = 0.0;
        rt->state_r[s].ic1eq = 0.0;
        rt->state_r[s].ic2eq = 0.0;
    }
}

static bool params_close(const SysEQBandParams *a, const SysEQBandParams *b) {
    return fabs(a->frequency_hz - b->frequency_hz) < 1e-3 &&
           fabs(a->gain_db - b->gain_db) < 1e-4 &&
           fabs(a->q - b->q) < 1e-4;
}

static inline uint64_t resolve_slot_key(const SysEQBandParams *band, uint32_t index) {
    if (band->band_id != 0u) {
        return band->band_id;
    }
    return ((uint64_t)(index + 1u)) | (1ULL << 63);
}

static BandRuntime *find_runtime_slot(SysEQEngine *engine, uint64_t key, const bool *matched) {
    for (uint32_t i = 0; i < SYSEQ_RUNTIME_SLOTS; ++i) {
        if (engine->bands[i].in_use && !matched[i] && engine->bands[i].slot_key == key) {
            return &engine->bands[i];
        }
    }
    return NULL;
}

static BandRuntime *allocate_runtime_slot(SysEQEngine *engine) {
    for (uint32_t i = 0; i < SYSEQ_RUNTIME_SLOTS; ++i) {
        if (!engine->bands[i].in_use) {
            return &engine->bands[i];
        }
    }
    // Fallback if all 48 slots are occupied by fading bands: reclaim the quietest retiring slot.
    BandRuntime *best = NULL;
    for (uint32_t i = 0; i < SYSEQ_RUNTIME_SLOTS; ++i) {
        if (engine->bands[i].pending_retire) {
            if (!best || engine->bands[i].current_mix < best->current_mix) {
                best = &engine->bands[i];
            }
        }
    }
    return best;
}

static void apply_snapshot_on_audio_thread(SysEQEngine *engine, const SysEQSnapshot *snap) {
    if (fabs(snap->sample_rate - engine->sample_rate) > 0.5) {
        configure_engine_sample_rate(engine, snap->sample_rate);
        clear_oversampler_states(engine);
        for (uint32_t i = 0; i < SYSEQ_RUNTIME_SLOTS; ++i) {
            BandRuntime *rt = &engine->bands[i];
            if (rt->in_use && rt->current.enabled) {
                clear_band_states(rt);
                rt->stage_count = design_band_stages(rt->current, engine->processing_sample_rate, rt->stages);
                clear_unused_stage_states(rt, rt->stage_count);
            }
        }
    }

    const uint32_t new_count = snap->band_count <= SYSEQ_MAX_BANDS ? snap->band_count : SYSEQ_MAX_BANDS;
    bool matched[SYSEQ_RUNTIME_SLOTS];
    memset(matched, 0, sizeof(matched));

    for (uint32_t i = 0; i < new_count; ++i) {
        const SysEQBandParams target = snap->bands[i];
        const uint64_t key = resolve_slot_key(&target, i);
        BandRuntime *rt = find_runtime_slot(engine, key, matched);

        if (rt != NULL) {
            const uint32_t slot_idx = (uint32_t)(rt - engine->bands);
            matched[slot_idx] = true;
            rt->pending_retire = false;

            const bool topology_changed = rt->target.type != target.type ||
                                          rt->target.slope != target.slope ||
                                          rt->target.channel_mode != target.channel_mode;

            rt->target = target;

            if (topology_changed) {
                if (rt->current_mix <= 0.0) {
                    rt->current = target;
                    rt->has_pending_topology = false;
                    rt->smoothing = false;
                    clear_band_states(rt);
                    rt->stage_count = design_band_stages(rt->current, engine->processing_sample_rate, rt->stages);
                    clear_unused_stage_states(rt, rt->stage_count);
                    rt->target_mix = target.enabled ? 1.0 : 0.0;
                } else {
                    // Fade out old topology cleanly, then swap at zero wet mix.
                    rt->has_pending_topology = true;
                    rt->smoothing = false;
                    rt->target_mix = 0.0;
                }
            } else if (rt->has_pending_topology) {
                // Keep fading down until the pending topology swap completes at zero mix.
                rt->target_mix = 0.0;
            } else {
                rt->target_mix = target.enabled ? 1.0 : 0.0;
                if (rt->current_mix <= 0.0 && target.enabled) {
                    rt->current = target;
                    rt->smoothing = false;
                    clear_band_states(rt);
                    rt->stage_count = design_band_stages(rt->current, engine->processing_sample_rate, rt->stages);
                    clear_unused_stage_states(rt, rt->stage_count);
                } else if (target.enabled) {
                    rt->current.enabled = true;
                    if (!params_close(&rt->current, &rt->target)) {
                        rt->smoothing = true;
                    }
                }
            }
        } else {
            BandRuntime *fresh = allocate_runtime_slot(engine);
            if (!fresh) {
                continue;
            }
            const uint32_t slot_idx = (uint32_t)(fresh - engine->bands);
            matched[slot_idx] = true;

            memset(fresh, 0, sizeof(*fresh));
            fresh->in_use = true;
            fresh->slot_key = key;
            fresh->current = target;
            fresh->target = target;
            fresh->states_cleared = true;
            fresh->current_mix = 0.0;
            fresh->target_mix = target.enabled ? 1.0 : 0.0;
            fresh->stage_count = design_band_stages(fresh->current, engine->processing_sample_rate, fresh->stages);
            clear_unused_stage_states(fresh, fresh->stage_count);
        }
    }

    // Smoothly fade out and retire any bands removed from the snapshot.
    for (uint32_t i = 0; i < SYSEQ_RUNTIME_SLOTS; ++i) {
        if (engine->bands[i].in_use && !matched[i]) {
            BandRuntime *rt = &engine->bands[i];
            if (rt->current_mix <= 0.0) {
                rt->in_use = false;
                rt->pending_retire = false;
                rt->has_pending_topology = false;
                rt->smoothing = false;
                rt->stage_count = 0;
                clear_band_states(rt);
            } else {
                rt->pending_retire = true;
                rt->has_pending_topology = false;
                rt->smoothing = false;
                rt->target_mix = 0.0;
            }
        }
    }

    engine->target_preamp_linear = db_to_linear(
        clamp_d(sanitize_finite(snap->global.preamp_db, 0.0), SYSEQ_MIN_PREAMP_DB, SYSEQ_MAX_PREAMP_DB)
    );
    engine->target_wet_mix = snap->global.bypassed ? 0.0 : 1.0;
    engine->applied_version = snap->version;
}

static void apply_pending_reset_on_audio_thread(SysEQEngine *engine) {
    const uint64_t req = atomic_load_explicit(&engine->reset_requested_gen, memory_order_acquire);
    if (req == engine->reset_applied_gen) {
        return;
    }
    engine->reset_applied_gen = req;
    clear_oversampler_states(engine);

    for (uint32_t i = 0; i < SYSEQ_RUNTIME_SLOTS; ++i) {
        BandRuntime *rt = &engine->bands[i];
        if (!rt->in_use) {
            continue;
        }
        clear_band_states(rt);
        if (rt->pending_retire) {
            rt->in_use = false;
            rt->pending_retire = false;
            rt->has_pending_topology = false;
            rt->smoothing = false;
            rt->stage_count = 0;
            rt->current_mix = 0.0;
            rt->target_mix = 0.0;
            continue;
        }
        rt->current = rt->target;
        rt->has_pending_topology = false;
        rt->smoothing = false;
        rt->target_mix = rt->target.enabled ? 1.0 : 0.0;
        rt->current_mix = rt->target_mix;
        rt->stage_count = design_band_stages(rt->current, engine->processing_sample_rate, rt->stages);
        clear_unused_stage_states(rt, rt->stage_count);
    }

    engine->current_preamp_linear = engine->target_preamp_linear;
    engine->current_wet_mix = engine->target_wet_mix;
    engine->states_cleared_for_bypass = (engine->current_wet_mix <= 1e-7);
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
    apply_pending_reset_on_audio_thread(engine);
}

static void step_band_smoothing(SysEQEngine *engine, uint32_t chunk_frames) {
    const double k = (chunk_frames == SYSEQ_SMOOTH_BLOCK_FRAMES)
        ? engine->param_smooth_coeff
        : (1.0 - exp(-(double)chunk_frames / (SYSEQ_PARAM_SMOOTH_TIME_SEC * engine->sample_rate)));

    for (uint32_t i = 0; i < SYSEQ_RUNTIME_SLOTS; ++i) {
        BandRuntime *rt = &engine->bands[i];
        if (!rt->in_use || !rt->smoothing) {
            continue;
        }

        // Smooth frequency and Q in log space for musical sweeps.
        const double log_f_curr = log(rt->current.frequency_hz);
        const double log_f_targ = log(rt->target.frequency_hz);
        rt->current.frequency_hz = exp(log_f_curr + k * (log_f_targ - log_f_curr));

        const double log_q_curr = log(rt->current.q);
        const double log_q_targ = log(rt->target.q);
        rt->current.q = exp(log_q_curr + k * (log_q_targ - log_q_curr));

        rt->current.gain_db += k * (rt->target.gain_db - rt->current.gain_db);

        if (params_close(&rt->current, &rt->target)) {
            rt->current = rt->target;
            rt->smoothing = false;
        }

        const uint32_t new_stages = design_band_stages(rt->current, engine->processing_sample_rate, rt->stages);
        if (new_stages < rt->stage_count) {
            clear_unused_stage_states(rt, new_stages);
        }
        rt->stage_count = new_stages;
    }
}

static inline void advance_band_mix(BandRuntime *rt, double step) {
    if (rt->current_mix < rt->target_mix) {
        rt->current_mix += step;
        if (rt->current_mix >= rt->target_mix) {
            rt->current_mix = rt->target_mix;
        }
    } else if (rt->current_mix > rt->target_mix) {
        rt->current_mix -= step;
        if (rt->current_mix <= rt->target_mix) {
            rt->current_mix = rt->target_mix;
        }
    }
}

static inline void process_sample_pair(SysEQEngine *engine, double dry_l, double dry_r, double *out_l, double *out_r) {
    if (!isfinite(dry_l)) dry_l = 0.0;
    if (!isfinite(dry_r)) dry_r = 0.0;

    engine->current_preamp_linear += engine->gain_smooth_coeff * (engine->target_preamp_linear - engine->current_preamp_linear);
    engine->current_wet_mix += engine->gain_smooth_coeff * (engine->target_wet_mix - engine->current_wet_mix);

    double wet_l = dry_l * engine->current_preamp_linear;
    double wet_r = dry_r * engine->current_preamp_linear;

    if (engine->current_wet_mix > 1e-7) {
        engine->states_cleared_for_bypass = false;
        const double mix_step = engine->mix_ramp_step;

        for (uint32_t b = 0; b < SYSEQ_RUNTIME_SLOTS; ++b) {
            BandRuntime *rt = &engine->bands[b];
            if (!rt->in_use) {
                continue;
            }

            if (rt->current_mix != rt->target_mix) {
                advance_band_mix(rt, mix_step);
            }

            if (rt->current_mix <= 0.0 && rt->target_mix <= 0.0) {
                if (rt->pending_retire) {
                    rt->in_use = false;
                    rt->pending_retire = false;
                    rt->has_pending_topology = false;
                    rt->smoothing = false;
                    rt->stage_count = 0;
                    clear_band_states(rt);
                    continue;
                }
                if (rt->has_pending_topology) {
                    rt->current = rt->target;
                    rt->has_pending_topology = false;
                    rt->smoothing = false;
                    clear_band_states(rt);
                    rt->stage_count = design_band_stages(rt->current, engine->processing_sample_rate, rt->stages);
                    clear_unused_stage_states(rt, rt->stage_count);
                    rt->target_mix = rt->target.enabled ? 1.0 : 0.0;
                    if (rt->target_mix <= 0.0) {
                        continue;
                    }
                    advance_band_mix(rt, mix_step);
                } else {
                    if (!rt->states_cleared) {
                        clear_band_states(rt);
                    }
                    continue;
                }
            }

            if (rt->stage_count == 0) {
                continue;
            }

            rt->states_cleared = false;
            const bool do_left = (rt->current.channel_mode != SYSEQ_CHANNEL_RIGHT);
            const bool do_right = (rt->current.channel_mode != SYSEQ_CHANNEL_LEFT);
            const double band_mix = rt->current_mix;

            double proc_l = wet_l;
            double proc_r = wet_r;
            for (uint32_t s = 0; s < rt->stage_count; ++s) {
                const SVFStage *st = &rt->stages[s];
                if (do_left) {
                    proc_l = process_svf_stage(proc_l, st, &rt->state_l[s]);
                }
                if (do_right) {
                    proc_r = process_svf_stage(proc_r, st, &rt->state_r[s]);
                }
            }

            if (band_mix >= 1.0) {
                if (do_left) wet_l = proc_l;
                if (do_right) wet_r = proc_r;
            } else {
                if (do_left) wet_l = wet_l + band_mix * (proc_l - wet_l);
                if (do_right) wet_r = wet_r + band_mix * (proc_r - wet_r);
            }
        }
    } else if (!engine->states_cleared_for_bypass) {
        for (uint32_t b = 0; b < SYSEQ_RUNTIME_SLOTS; ++b) {
            if (engine->bands[b].in_use) {
                clear_band_states(&engine->bands[b]);
            }
        }
        engine->states_cleared_for_bypass = true;
    }

    const double mix = engine->current_wet_mix;
    const double final_l = dry_l + mix * (wet_l - dry_l);
    const double final_r = dry_r + mix * (wet_r - dry_r);
    *out_l = isfinite(final_l) ? final_l : 0.0;
    *out_r = isfinite(final_r) ? final_r : 0.0;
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
    p.band_id = 0;
    return p;
}

SysEQEngine *syseq_engine_create(double sample_rate) {
    SysEQEngine *engine = (SysEQEngine *)calloc(1, sizeof(SysEQEngine));
    if (!engine) {
        return NULL;
    }

    const double safe_sr = (isfinite(sample_rate) && sample_rate > 1000.0) ? sample_rate : 48000.0;
    engine->current_preamp_linear = 1.0;
    engine->target_preamp_linear = 1.0;
    engine->current_wet_mix = 1.0;
    engine->target_wet_mix = 1.0;
    engine->states_cleared_for_bypass = false;
    configure_engine_sample_rate(engine, safe_sr);

    for (int i = 0; i < 3; ++i) {
        engine->slots[i].sample_rate = safe_sr;
        engine->slots[i].global.bypassed = false;
        engine->slots[i].global.preamp_db = 0.0;
    }
    engine->latest_published = engine->slots[0];

    engine->reader_slot = 0;
    engine->writer_slot = 1;
    atomic_init(&engine->shared_slot, 2u);
    atomic_init(&engine->reset_requested_gen, 0u);
    engine->reset_applied_gen = 0;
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
    atomic_fetch_add_explicit(&engine->reset_requested_gen, 1u, memory_order_release);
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
    if (!engine || !isfinite(sample_rate) || sample_rate <= 1000.0) {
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
    draft.sample_rate = (isfinite(engine->latest_published.sample_rate) && engine->latest_published.sample_rate > 1000.0)
        ? engine->latest_published.sample_rate
        : 48000.0;

    const uint32_t clamped_count = (bands && band_count > 0)
        ? (band_count <= SYSEQ_MAX_BANDS ? band_count : SYSEQ_MAX_BANDS)
        : 0;

    for (uint32_t i = 0; i < clamped_count; ++i) {
        draft.bands[i] = sanitize_band(bands[i]);
    }
    draft.band_count = clamped_count;
    draft.global.bypassed = global.bypassed;
    draft.global.preamp_db = clamp_d(sanitize_finite(global.preamp_db, 0.0), SYSEQ_MIN_PREAMP_DB, SYSEQ_MAX_PREAMP_DB);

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
        step_band_smoothing(engine, chunk);

        if (engine->oversample_2x) {
            for (uint32_t i = 0; i < chunk; ++i) {
                const uint32_t idx = (offset + i) * stride;
                double dry_l = (double)left[idx];
                double dry_r = (double)right[idx];
                if (!isfinite(dry_l)) dry_l = 0.0;
                if (!isfinite(dry_r)) dry_r = 0.0;

                double l_even = 0.0, l_odd = 0.0;
                double r_even = 0.0, r_odd = 0.0;
                upsample_2x(&engine->os_l, dry_l, &l_even, &l_odd);
                upsample_2x(&engine->os_r, dry_r, &r_even, &r_odd);

                double wl_even = 0.0, wr_even = 0.0;
                double wl_odd = 0.0, wr_odd = 0.0;
                process_sample_pair(engine, l_even, r_even, &wl_even, &wr_even);
                process_sample_pair(engine, l_odd, r_odd, &wl_odd, &wr_odd);

                const double out_l = downsample_2x(&engine->os_l, wl_even, wl_odd);
                const double out_r = downsample_2x(&engine->os_r, wr_even, wr_odd);
                left[idx] = (float)(isfinite(out_l) ? out_l : 0.0);
                right[idx] = (float)(isfinite(out_r) ? out_r : 0.0);
            }
        } else {
            for (uint32_t i = 0; i < chunk; ++i) {
                const uint32_t idx = (offset + i) * stride;
                double out_l = 0.0;
                double out_r = 0.0;
                process_sample_pair(engine, (double)left[idx], (double)right[idx], &out_l, &out_r);
                left[idx] = (float)out_l;
                right[idx] = (float)out_r;
            }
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

static double svf_stage_magnitude_squared(const SVFStage *st, double tan_half_w) {
    if (st->is_identity) {
        return 1.0;
    }
    const double t = tan_half_w / st->g;
    if (st->is_first_order) {
        const double re = st->m0 + st->m1;
        const double im = st->m0 * t;
        const double num = re * re + im * im;
        const double den = 1.0 + t * t;
        const double ratio = num / den;
        return clamp_d(ratio, 1e-30, 1e30);
    }

    const double one_minus_t2 = 1.0 - t * t;
    const double re = st->m0 * one_minus_t2 + st->m2;
    const double im = t * (st->m0 * st->k + st->m1);
    const double num = re * re + im * im;
    const double kt = st->k * t;
    const double den = one_minus_t2 * one_minus_t2 + kt * kt;

    if (den <= 1e-30) {
        return num <= 1e-30 ? 1.0 : 1e30;
    }
    return clamp_d(num / den, 1e-30, 1e30);
}

static bool band_applies_to_channel(SysEQChannelMode band_mode, SysEQChannelMode query_channel) {
    if (query_channel == SYSEQ_CHANNEL_STEREO) {
        return true;
    }
    if (band_mode == SYSEQ_CHANNEL_STEREO) {
        return true;
    }
    return band_mode == query_channel;
}

void syseq_compute_channel_magnitude_response(
    const SysEQBandParams *bands,
    uint32_t band_count,
    SysEQGlobalParams global,
    SysEQChannelMode channel,
    double sample_rate,
    const double *frequencies_hz,
    double *out_magnitudes_db,
    uint32_t point_count
) {
    if (!frequencies_hz || !out_magnitudes_db || point_count == 0) {
        return;
    }

    const double safe_sr = (isfinite(sample_rate) && sample_rate > 1000.0) ? sample_rate : 48000.0;
    const double proc_sr = effective_processing_sample_rate(safe_sr);
    if (global.bypassed) {
        for (uint32_t p = 0; p < point_count; ++p) {
            out_magnitudes_db[p] = 0.0;
        }
        return;
    }

    SVFStage all_stages[SYSEQ_MAX_BANDS][SYSEQ_MAX_STAGES];
    uint32_t stage_counts[SYSEQ_MAX_BANDS];
    const uint32_t count = (bands && band_count > 0)
        ? (band_count <= SYSEQ_MAX_BANDS ? band_count : SYSEQ_MAX_BANDS)
        : 0;

    for (uint32_t b = 0; b < count; ++b) {
        const SysEQBandParams clean = sanitize_band(bands[b]);
        if (band_applies_to_channel(clean.channel_mode, channel)) {
            stage_counts[b] = design_band_stages(clean, proc_sr, all_stages[b]);
        } else {
            stage_counts[b] = 0;
        }
    }

    const double preamp_db = clamp_d(sanitize_finite(global.preamp_db, 0.0), SYSEQ_MIN_PREAMP_DB, SYSEQ_MAX_PREAMP_DB);

    for (uint32_t p = 0; p < point_count; ++p) {
        const double f = clamp_d(sanitize_finite(frequencies_hz[p], 1000.0), 1.0, 0.499 * proc_sr);
        const double tan_half_w = tan(M_PI * f / proc_sr);

        double total_db = preamp_db;
        for (uint32_t b = 0; b < count; ++b) {
            for (uint32_t s = 0; s < stage_counts[b]; ++s) {
                total_db += 10.0 * log10(svf_stage_magnitude_squared(&all_stages[b][s], tan_half_w));
            }
        }
        out_magnitudes_db[p] = total_db;
    }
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
    syseq_compute_channel_magnitude_response(
        bands,
        band_count,
        global,
        SYSEQ_CHANNEL_STEREO,
        sample_rate,
        frequencies_hz,
        out_magnitudes_db,
        point_count
    );
}

void syseq_compute_band_magnitude_response(
    SysEQBandParams band,
    double sample_rate,
    const double *frequencies_hz,
    double *out_magnitudes_db,
    uint32_t point_count
) {
    SysEQGlobalParams neutral = {false, 0.0};
    syseq_compute_channel_magnitude_response(
        &band,
        1,
        neutral,
        SYSEQ_CHANNEL_STEREO,
        sample_rate,
        frequencies_hz,
        out_magnitudes_db,
        point_count
    );
}
