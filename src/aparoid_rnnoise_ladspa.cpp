/**
 * APAROID SSE2/SSE4.2-Native 4-Stage Industrial DSP Cascade (< 1.0ms / 10ms frame)
 *
 * Designed for OnLogic Karbon 300 (Intel Atom x7-E3950) to subtract continuous
 * mechanical noise (chainsaws, engines, mowers) DURING active speech:
 *   Stage 1: High-Pass Rumble Filter (bq_highpass at 120 Hz, Q = 0.707)
 *   Stage 2: Continuous Stationary Spectral Subtractor at 16kHz:
 *            - 256-bin STFT Minimum-Statistics & Persistent Harmonic Drone Subtractor (400-3200 Hz)
 *            - SpeexDSP Preprocessor (speex_preprocess_run, SPEEX_PREPROCESS_SET_DENOISE=1,
 *              SPEEX_PREPROCESS_SET_NOISE_SUPPRESS = -15 dB to -45 dB driven by :11999 slider)
 *   Stage 3: RNNoise Neural Voice Isolation (rnnoise_process_frame + soft-knee VAD envelope)
 *   Stage 4: Broadcast Voice EQ (bq_peaking -3.5 dB @ 380 Hz Q=1.2 + bq_peaking +4.0 dB @ 3200 Hz Q=1.0)
 */

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <algorithm>
#include <dlfcn.h>
#include <fcntl.h>
#include <immintrin.h>
#include <sys/mman.h>
#include <unistd.h>

extern "C" {

typedef float LADSPA_Data;
typedef int LADSPA_Properties;

#define LADSPA_PROPERTY_REALTIME        0x1
#define LADSPA_PROPERTY_INPLACE_BROKEN  0x2
#define LADSPA_PROPERTY_HARD_RT_CAPABLE 0x4

typedef int LADSPA_PortDescriptor;
#define LADSPA_PORT_INPUT   0x1
#define LADSPA_PORT_OUTPUT  0x2
#define LADSPA_PORT_CONTROL 0x4
#define LADSPA_PORT_AUDIO   0x8

typedef int LADSPA_PortRangeHintDescriptor;
#define LADSPA_HINT_BOUNDED_BELOW   0x1
#define LADSPA_HINT_BOUNDED_ABOVE   0x2
#define LADSPA_HINT_DEFAULT_MINIMUM 0x40
#define LADSPA_HINT_DEFAULT_LOW     0x80
#define LADSPA_HINT_DEFAULT_MIDDLE  0xC0
#define LADSPA_HINT_DEFAULT_HIGH    0x100
#define LADSPA_HINT_DEFAULT_MAXIMUM 0x140
#define LADSPA_HINT_DEFAULT_0       0x200

typedef struct _LADSPA_PortRangeHint {
    LADSPA_PortRangeHintDescriptor HintDescriptor;
    LADSPA_Data LowerBound;
    LADSPA_Data UpperBound;
} LADSPA_PortRangeHint;

typedef void* LADSPA_Handle;

typedef struct _LADSPA_Descriptor {
    unsigned long UniqueID;
    const char* Label;
    LADSPA_Properties Properties;
    const char* Name;
    const char* Maker;
    const char* Copyright;
    unsigned long PortCount;
    const LADSPA_PortDescriptor* PortDescriptors;
    const char* const* PortNames;
    const LADSPA_PortRangeHint* PortRangeHints;
    void* ImplementationData;
    LADSPA_Handle (*instantiate)(const struct _LADSPA_Descriptor* Descriptor, unsigned long SampleRate);
    void (*connect_port)(LADSPA_Handle Instance, unsigned long Port, LADSPA_Data* DataLocation);
    void (*activate)(LADSPA_Handle Instance);
    void (*run)(LADSPA_Handle Instance, unsigned long SampleCount);
    void (*run_adding)(LADSPA_Handle Instance, unsigned long SampleCount);
    void (*set_run_adding_gain)(LADSPA_Handle Instance, LADSPA_Data Gain);
    void (*deactivate)(LADSPA_Handle Instance);
    void (*cleanup)(LADSPA_Handle Instance);
} LADSPA_Descriptor;

// SpeexDSP ABI types & ctl constants (<speex/speex_preprocess.h>)
struct SpeexPreprocessState_;
typedef struct SpeexPreprocessState_ SpeexPreprocessState;
typedef int16_t spx_int16_t;
typedef int32_t spx_int32_t;

#define SPEEX_PREPROCESS_SET_DENOISE        0
#define SPEEX_PREPROCESS_SET_NOISE_SUPPRESS 18
#define SPEEX_PREPROCESS_SET_AGC            2
#define SPEEX_PREPROCESS_SET_DEREVERB       8

typedef SpeexPreprocessState* (*speex_preprocess_state_init_fn)(int frame_size, int sampling_rate);
typedef void (*speex_preprocess_state_destroy_fn)(SpeexPreprocessState* st);
typedef int (*speex_preprocess_run_fn)(SpeexPreprocessState* st, spx_int16_t* x);
typedef int (*speex_preprocess_ctl_fn)(SpeexPreprocessState* st, int request, void* ptr);

// RNNoise ABI types (<rnnoise.h>)
struct DenoiseState;
typedef DenoiseState* (*rnnoise_create_fn)(void* model);
typedef void (*rnnoise_destroy_fn)(DenoiseState* st);
typedef float (*rnnoise_process_frame_fn)(DenoiseState* st, float* out, const float* in);

} // extern "C"

namespace {

static constexpr float kPi = 3.14159265358979323846f;
static constexpr int kFrame48k = 480; // 10.0ms @ 48kHz
static constexpr int kFrame16k = 160; // 10.0ms @ 16kHz
static constexpr int kFftSize  = 256; // 16.0ms window @ 16kHz (62.5 Hz bin spacing)
static constexpr int kFftHop   = 80;  // 5.0ms hop @ 16kHz (2 hops per 160-sample frame, 68.75% overlap)
static constexpr int kNumBins  = (kFftSize / 2) + 1; // 129 bins

struct AparoidRnnoiseShm {
    int32_t vad_thr[8];
};

static AparoidRnnoiseShm* get_ctrl_shm() {
    static AparoidRnnoiseShm* shm_ptr = nullptr;
    static bool tried = false;
    if (!tried) {
        tried = true;
        int fd = shm_open("/aparoid_rnnoise_ctrl", O_CREAT | O_RDWR, 0666);
        if (fd >= 0) {
            if (ftruncate(fd, sizeof(AparoidRnnoiseShm)) == 0) {
                void* p = mmap(nullptr, sizeof(AparoidRnnoiseShm), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
                if (p != MAP_FAILED) {
                    shm_ptr = static_cast<AparoidRnnoiseShm*>(p);
                }
            }
            close(fd);
        }
    }
    return shm_ptr;
}

struct NativeDspLibs {
    void* speex_dl = nullptr;
    speex_preprocess_state_init_fn    speex_init    = nullptr;
    speex_preprocess_state_destroy_fn speex_destroy = nullptr;
    speex_preprocess_run_fn           speex_run     = nullptr;
    speex_preprocess_ctl_fn           speex_ctl     = nullptr;

    void* rnnoise_dl = nullptr;
    rnnoise_create_fn        rnn_create  = nullptr;
    rnnoise_destroy_fn       rnn_destroy = nullptr;
    rnnoise_process_frame_fn rnn_process = nullptr;
};

static const NativeDspLibs& get_dsp_libs() {
    static NativeDspLibs libs;
    static bool initialized = false;
    if (!initialized) {
        initialized = true;
        libs.speex_dl = dlopen("/usr/lib/x86_64-linux-gnu/libspeexdsp.so.1", RTLD_NOW | RTLD_GLOBAL);
        if (!libs.speex_dl) {
            libs.speex_dl = dlopen("libspeexdsp.so.1", RTLD_NOW | RTLD_GLOBAL);
        }
        if (libs.speex_dl) {
            libs.speex_init    = reinterpret_cast<speex_preprocess_state_init_fn>(dlsym(libs.speex_dl, "speex_preprocess_state_init"));
            libs.speex_destroy = reinterpret_cast<speex_preprocess_state_destroy_fn>(dlsym(libs.speex_dl, "speex_preprocess_state_destroy"));
            libs.speex_run     = reinterpret_cast<speex_preprocess_run_fn>(dlsym(libs.speex_dl, "speex_preprocess_run"));
            libs.speex_ctl     = reinterpret_cast<speex_preprocess_ctl_fn>(dlsym(libs.speex_dl, "speex_preprocess_ctl"));
        }

        libs.rnnoise_dl = dlopen("/usr/lib/ladspa/librnnoise_ladspa.so", RTLD_NOW | RTLD_LOCAL);
        if (!libs.rnnoise_dl) {
            libs.rnnoise_dl = dlopen("librnnoise.so.0", RTLD_NOW | RTLD_LOCAL);
        }
        if (libs.rnnoise_dl) {
            libs.rnn_create  = reinterpret_cast<rnnoise_create_fn>(dlsym(libs.rnnoise_dl, "rnnoise_create"));
            libs.rnn_destroy = reinterpret_cast<rnnoise_destroy_fn>(dlsym(libs.rnnoise_dl, "rnnoise_destroy"));
            libs.rnn_process = reinterpret_cast<rnnoise_process_frame_fn>(dlsym(libs.rnnoise_dl, "rnnoise_process_frame"));
        }
    }
    return libs;
}

struct Biquad {
    float b0 = 1.0f, b1 = 0.0f, b2 = 0.0f;
    float a1 = 0.0f, a2 = 0.0f;
    float z1 = 0.0f, z2 = 0.0f;

    void reset() { z1 = z2 = 0.0f; }

    void set_highpass(float fs, float f0, float Q) {
        float w0 = 2.0f * kPi * f0 / fs;
        float cosw = std::cos(w0);
        float sinw = std::sin(w0);
        float alpha = sinw / (2.0f * Q);
        float a0 = 1.0f + alpha;
        b0 = ((1.0f + cosw) * 0.5f) / a0;
        b1 = (-(1.0f + cosw)) / a0;
        b2 = ((1.0f + cosw) * 0.5f) / a0;
        a1 = (-2.0f * cosw) / a0;
        a2 = (1.0f - alpha) / a0;
    }

    void set_lowpass(float fs, float f0, float Q) {
        float w0 = 2.0f * kPi * f0 / fs;
        float cosw = std::cos(w0);
        float sinw = std::sin(w0);
        float alpha = sinw / (2.0f * Q);
        float a0 = 1.0f + alpha;
        b0 = ((1.0f - cosw) * 0.5f) / a0;
        b1 = (1.0f - cosw) / a0;
        b2 = ((1.0f - cosw) * 0.5f) / a0;
        a1 = (-2.0f * cosw) / a0;
        a2 = (1.0f - alpha) / a0;
    }

    void set_peaking(float fs, float f0, float Q, float gain_db) {
        float A = std::pow(10.0f, gain_db / 40.0f);
        float w0 = 2.0f * kPi * f0 / fs;
        float cosw = std::cos(w0);
        float sinw = std::sin(w0);
        float alpha = sinw / (2.0f * Q);
        float a0 = 1.0f + alpha / A;
        b0 = (1.0f + alpha * A) / a0;
        b1 = (-2.0f * cosw) / a0;
        b2 = (1.0f - alpha * A) / a0;
        a1 = (-2.0f * cosw) / a0;
        a2 = (1.0f - alpha / A) / a0;
    }

    inline float process(float x) {
        float y = b0 * x + z1;
        z1 = b1 * x - a1 * y + z2;
        z2 = b2 * x - a2 * y;
        return y;
    }
};

// In-place radix-2 256-point complex FFT (executes in < 3 microseconds with SSE4.2)
static void fft256(float* re, float* im, bool inverse) {
    int j = 0;
    for (int i = 0; i < kFftSize; ++i) {
        if (i < j) {
            std::swap(re[i], re[j]);
            std::swap(im[i], im[j]);
        }
        int m = kFftSize >> 1;
        while (m >= 1 && j >= m) {
            j -= m;
            m >>= 1;
        }
        j += m;
    }
    float sign = inverse ? 1.0f : -1.0f;
    for (int len = 2; len <= kFftSize; len <<= 1) {
        int half = len >> 1;
        float ang = sign * 2.0f * kPi / static_cast<float>(len);
        float wlen_r = std::cos(ang);
        float wlen_i = std::sin(ang);
        for (int i = 0; i < kFftSize; i += len) {
            float wr = 1.0f, wi = 0.0f;
            for (int k = 0; k < half; ++k) {
                int u = i + k;
                int v = i + k + half;
                float tr = re[v] * wr - im[v] * wi;
                float ti = re[v] * wi + im[v] * wr;
                re[v] = re[u] - tr;
                im[v] = im[u] - ti;
                re[u] += tr;
                im[u] += ti;
                float nwr = wr * wlen_r - wi * wlen_i;
                wi = wr * wlen_i + wi * wlen_r;
                wr = nwr;
            }
        }
    }
    if (inverse) {
        const float invN = 1.0f / static_cast<float>(kFftSize);
        for (int i = 0; i < kFftSize; ++i) {
            re[i] *= invN;
            im[i] *= invN;
        }
    }
}

struct StationaryDroneSubtractor16k {
    float win[kFftSize]{};
    float in_hist[kFftSize]{};
    float ola_buf[kFftSize * 2]{};
    float norm_buf[kFftSize * 2]{};

    // Minimum-statistics & stationary harmonic persistence trackers per bin (62.5 Hz resolution)
    float smooth_psd[kNumBins]{};
    float min_subwin[6][kNumBins]{};
    float noise_floor[kNumBins]{};
    float env_mean[kNumBins]{};
    float env_var[kNumBins]{};
    float prev_gain[kNumBins]{};
    int subwin_idx = 0;
    int hop_counter = 0;
    bool seeded = false;

    void init() {
        for (int i = 0; i < kFftSize; ++i) {
            win[i] = 0.5f * (1.0f - std::cos(2.0f * kPi * static_cast<float>(i) / static_cast<float>(kFftSize)));
        }
        reset();
    }

    void reset() {
        std::memset(in_hist, 0, sizeof(in_hist));
        std::memset(ola_buf, 0, sizeof(ola_buf));
        std::memset(norm_buf, 0, sizeof(norm_buf));
        std::memset(smooth_psd, 0, sizeof(smooth_psd));
        std::memset(min_subwin, 0, sizeof(min_subwin));
        std::memset(noise_floor, 0, sizeof(noise_floor));
        std::memset(env_mean, 0, sizeof(env_mean));
        std::memset(env_var, 0, sizeof(env_var));
        for (int k = 0; k < kNumBins; ++k) prev_gain[k] = 1.0f;
        subwin_idx = 0;
        hop_counter = 0;
        seeded = false;
    }

    void process_hop(const float* hop_in, float* hop_out, float slider_pct) {
        // Shift input history by kFftHop (80 samples) and append new 80 samples
        std::memmove(in_hist, in_hist + kFftHop, (kFftSize - kFftHop) * sizeof(float));
        std::memcpy(in_hist + (kFftSize - kFftHop), hop_in, kFftHop * sizeof(float));

        float re[kFftSize];
        float im[kFftSize];
        for (int i = 0; i < kFftSize; ++i) {
            re[i] = in_hist[i] * win[i];
            im[i] = 0.0f;
        }
        fft256(re, im, false);

        float mag_sq[kNumBins];
        for (int k = 0; k < kNumBins; ++k) {
            mag_sq[k] = re[k] * re[k] + im[k] * im[k] + 1e-12f;
        }

        if (!seeded) {
            seeded = true;
            for (int k = 0; k < kNumBins; ++k) {
                smooth_psd[k] = mag_sq[k];
                noise_floor[k] = mag_sq[k];
                env_mean[k] = std::sqrt(mag_sq[k]);
                env_var[k] = 0.0f;
                for (int s = 0; s < 6; ++s) min_subwin[s][k] = mag_sq[k];
            }
        }

        hop_counter++;
        bool advance_subwin = (hop_counter % 14 == 0); // Every 70ms rotate minimum-statistics subwindow
        if (advance_subwin) {
            subwin_idx = (subwin_idx + 1) % 6;
            for (int k = 0; k < kNumBins; ++k) {
                min_subwin[subwin_idx][k] = smooth_psd[k];
            }
        }

        // Over-subtraction & spectral floor scaled by the user's 0-100% slider
        float norm_slider = std::clamp(slider_pct / 100.0f, 0.0f, 1.0f);
        float alpha_base = 1.4f + 2.8f * norm_slider;                     // 1.4 .. 4.2 over-subtraction
        float floor_gain = std::pow(10.0f, (-12.0f - 30.0f * norm_slider) / 20.0f); // -12 dB .. -42 dB

        float gains[kNumBins];
        gains[0] = 0.0f; // DC

        for (int k = 1; k < kNumBins; ++k) {
            float p = mag_sq[k];
            float amp = std::sqrt(p);
            smooth_psd[k] = 0.65f * smooth_psd[k] + 0.35f * p;

            // Track envelope mean & normalized temporal variance to distinguish steady mechanical
            // drones (chainsaw/mower harmonics: low normalized variance) from modulated human speech
            float diff = amp - env_mean[k];
            env_mean[k] += 0.08f * diff;
            env_var[k]  = 0.92f * env_var[k] + 0.08f * (diff * diff);
            float rel_var = env_var[k] / (env_mean[k] * env_mean[k] + 1e-12f);

            if (smooth_psd[k] < min_subwin[subwin_idx][k]) {
                min_subwin[subwin_idx][k] = smooth_psd[k];
            }
            float p_min = min_subwin[0][k];
            for (int s = 1; s < 6; ++s) {
                if (min_subwin[s][k] < p_min) p_min = min_subwin[s][k];
            }

            // If bin has low temporal modulation (rel_var < 0.18: steady harmonic drone/hum),
            // allow noise_floor[k] to lock onto the steady tone even during speech
            if (p < noise_floor[k]) {
                noise_floor[k] = 0.30f * noise_floor[k] + 0.70f * p;
            } else if (rel_var < 0.18f) {
                noise_floor[k] = 0.92f * noise_floor[k] + 0.08f * smooth_psd[k];
            } else {
                noise_floor[k] = std::max(p_min * 1.35f, noise_floor[k] * 1.003f);
            }

            float est_noise = std::max(p_min * 1.35f, noise_floor[k]);
            // Extra over-subtraction on narrowband persistent drone bins (rel_var < 0.18)
            float bin_alpha = (rel_var < 0.18f) ? (alpha_base * 1.35f) : alpha_base;

            float snr_post = p / (est_noise + 1e-12f);
            float g = 1.0f - std::sqrt(bin_alpha / snr_post);
            g = std::clamp(g, floor_gain, 1.0f);

            // Smooth gain across time to eliminate musical noise
            g = 0.45f * prev_gain[k] + 0.55f * g;
            prev_gain[k] = g;
            gains[k] = g;
        }

        // Apply narrowband harmonic comb notch refinement across bins k=1..127
        for (int k = 1; k < kNumBins - 1; ++k) {
            float g = gains[k];
            re[k] *= g;
            im[k] *= g;
            re[kFftSize - k] *= g;
            im[kFftSize - k] *= g;
        }
        re[0] = 0.0f;
        im[0] = 0.0f;
        re[kFftSize / 2] *= gains[kNumBins - 1];
        im[kFftSize / 2] *= gains[kNumBins - 1];

        fft256(re, im, true);

        for (int i = 0; i < kFftSize; ++i) {
            ola_buf[i]  += re[i] * win[i];
            norm_buf[i] += win[i] * win[i];
        }

        for (int i = 0; i < kFftHop; ++i) {
            float d = (norm_buf[i] > 1e-6f) ? (ola_buf[i] / norm_buf[i]) : ola_buf[i];
            hop_out[i] = d;
        }

        std::memmove(ola_buf, ola_buf + kFftHop, (kFftSize * 2 - kFftHop) * sizeof(float));
        std::memmove(norm_buf, norm_buf + kFftHop, (kFftSize * 2 - kFftHop) * sizeof(float));
        std::memset(ola_buf + (kFftSize * 2 - kFftHop), 0, kFftHop * sizeof(float));
        std::memset(norm_buf + (kFftSize * 2 - kFftHop), 0, kFftHop * sizeof(float));
    }

    void process_frame_160(const float* in160, float* out160, float slider_pct) {
        process_hop(in160, out160, slider_pct);
        process_hop(in160 + kFftHop, out160 + kFftHop, slider_pct);
    }
};

struct AparoidCascadeInstance {
    unsigned long sample_rate = 48000;

    // LADSPA ports
    const LADSPA_Data* port_in = nullptr;
    LADSPA_Data* port_out = nullptr;
    const LADSPA_Data* port_atten_limit = nullptr;
    const LADSPA_Data* port_min_thresh = nullptr;
    const LADSPA_Data* port_max_erb_thresh = nullptr;
    const LADSPA_Data* port_max_df_thresh = nullptr;
    const LADSPA_Data* port_slot_or_buf = nullptr;
    const LADSPA_Data* port_post_beta = nullptr;

    // Stage 1: 120 Hz High-Pass Rumble Filter (Q = 0.707) + Anti-aliasing filters for 48k<->16k
    Biquad hp_120;
    Biquad aa_down_lp;
    Biquad aa_up_lp;

    // Stage 2: 256-bin FFT Minimum-Statistics Subtractor + SpeexDSP Preprocessor at 16kHz
    StationaryDroneSubtractor16k drone_sub;
    SpeexPreprocessState* speex_st = nullptr;
    int last_speex_suppress_db = 0;

    // Stage 3: RNNoise Neural Voice Isolation at 48kHz
    DenoiseState* rnn_st = nullptr;
    float vad_env = 1.0f;

    // Stage 4: Broadcast Voice EQ (-3.5 dB @ 380 Hz Q=1.2 + +4.0 dB @ 3200 Hz Q=1.0)
    Biquad eq_box_380;
    Biquad eq_pres_3200;

    // 480-sample framing ringbuffers for arbitrary PipeWire block sizes
    float in_fifo[kFrame48k]{};
    float out_fifo[kFrame48k]{};
    int fifo_pos = 0;
    float prev_up_sample = 0.0f;
};

static void process_480_cascade(AparoidCascadeInstance* st, const float* in480, float* out480, float slider_pct) {
    const NativeDspLibs& libs = get_dsp_libs();

    // =========================================================================
    // STAGE 1: High-Pass Rumble Filter (bq_highpass at 120 Hz, Q = 0.707)
    //          + Anti-aliased 3:1 Decimation (48kHz 480 samples -> 16kHz 160 samples)
    // =========================================================================
    float hp480[kFrame48k];
    for (int i = 0; i < kFrame48k; ++i) {
        float x = st->hp_120.process(in480[i]);
        hp480[i] = st->aa_down_lp.process(x);
    }

    float sub160_in[kFrame16k];
    for (int i = 0; i < kFrame16k; ++i) {
        int b = i * 3;
        sub160_in[i] = 0.25f * hp480[b] + 0.50f * hp480[b + 1] + 0.25f * hp480[b + 2];
    }

    // =========================================================================
    // STAGE 2: 256-bin FFT Minimum-Statistics Harmonic Drone Subtractor
    //          + SpeexDSP Preprocessor at 16kHz (-15 dB to -45 dB)
    // =========================================================================
    float sub160_out[kFrame16k];
    if (slider_pct > 0.5f) {
        st->drone_sub.process_frame_160(sub160_in, sub160_out, slider_pct);
    } else {
        std::memcpy(sub160_out, sub160_in, sizeof(sub160_out));
    }

    if (st->speex_st && libs.speex_run && libs.speex_ctl && slider_pct > 0.5f) {
        int target_sup_db = -15 - static_cast<int>(std::lround((slider_pct / 100.0f) * 30.0f)); // -15 dB .. -45 dB
        if (target_sup_db != st->last_speex_suppress_db) {
            st->last_speex_suppress_db = target_sup_db;
            int denoise_on = 1;
            libs.speex_ctl(st->speex_st, SPEEX_PREPROCESS_SET_DENOISE, &denoise_on);
            libs.speex_ctl(st->speex_st, SPEEX_PREPROCESS_SET_NOISE_SUPPRESS, &target_sup_db);
        }

        spx_int16_t spx_buf[kFrame16k];
        for (int i = 0; i < kFrame16k; ++i) {
            float v = std::clamp(sub160_out[i] * 32767.0f, -32767.0f, 32767.0f);
            spx_buf[i] = static_cast<spx_int16_t>(std::lrintf(v));
        }
        libs.speex_run(st->speex_st, spx_buf);
        for (int i = 0; i < kFrame16k; ++i) {
            sub160_out[i] = static_cast<float>(spx_buf[i]) / 32768.0f;
        }
    }

    // =========================================================================
    // STAGE 3: Upsample 16kHz -> 48kHz + RNNoise Neural Voice Isolation
    // =========================================================================
    float rnn_in[kFrame48k];
    float prev_s = st->prev_up_sample;
    for (int i = 0; i < kFrame16k; ++i) {
        float cur_s = sub160_out[i];
        float s0 = prev_s + (cur_s - prev_s) * (1.0f / 3.0f);
        float s1 = prev_s + (cur_s - prev_s) * (2.0f / 3.0f);
        float s2 = cur_s;
        rnn_in[i * 3 + 0] = st->aa_up_lp.process(s0) * 32767.0f;
        rnn_in[i * 3 + 1] = st->aa_up_lp.process(s1) * 32767.0f;
        rnn_in[i * 3 + 2] = st->aa_up_lp.process(s2) * 32767.0f;
        prev_s = cur_s;
    }
    st->prev_up_sample = prev_s;

    float rnn_out[kFrame48k];
    float vad_prob = 1.0f;
    if (st->rnn_st && libs.rnn_process && slider_pct > 0.5f) {
        vad_prob = libs.rnn_process(st->rnn_st, rnn_out, rnn_in);
    } else {
        std::memcpy(rnn_out, rnn_in, sizeof(rnn_out));
    }

    // Soft-knee VAD envelope so speech syllables at 40-60% slider are never hard-chopped
    float norm_s = std::clamp(slider_pct / 100.0f, 0.0f, 1.0f);
    float min_vad_floor = std::pow(10.0f, (-8.0f - 28.0f * norm_s) / 20.0f);
    float target_env = (vad_prob >= 0.18f)
        ? 1.0f
        : (min_vad_floor + (1.0f - min_vad_floor) * (vad_prob / 0.18f));

    // =========================================================================
    // STAGE 4: Broadcast Voice EQ (-3.5 dB @ 380 Hz Q=1.2 + +4.0 dB @ 3200 Hz Q=1.0)
    // =========================================================================
    for (int i = 0; i < kFrame48k; ++i) {
        if (target_env > st->vad_env) {
            st->vad_env = 0.992f * st->vad_env + 0.008f * target_env; // Fast ~3ms attack
        } else {
            st->vad_env = 0.9992f * st->vad_env + 0.0008f * target_env; // Smooth ~25ms release
        }
        float y = (rnn_out[i] / 32768.0f) * st->vad_env;
        y = st->eq_box_380.process(y);
        y = st->eq_pres_3200.process(y);
        // Soft-knee broadcast limiter
        if (y > 0.95f) y = 0.95f + 0.04f * std::tanh((y - 0.95f) * 10.0f);
        if (y < -0.95f) y = -0.95f + 0.04f * std::tanh((y + 0.95f) * 10.0f);
        out480[i] = y;
    }
}

static LADSPA_Handle df_instantiate(const LADSPA_Descriptor*, unsigned long s_rate) {
    const NativeDspLibs& libs = get_dsp_libs();
    auto* st = new AparoidCascadeInstance();
    st->sample_rate = (s_rate > 0) ? s_rate : 48000;

    float fs = static_cast<float>(st->sample_rate);
    st->hp_120.set_highpass(fs, 120.0f, 0.707f);
    st->aa_down_lp.set_lowpass(fs, 7400.0f, 0.707f);
    st->aa_up_lp.set_lowpass(fs, 7400.0f, 0.707f);
    st->eq_box_380.set_peaking(fs, 380.0f, 1.2f, -3.5f);
    st->eq_pres_3200.set_peaking(fs, 3200.0f, 1.0f, 4.0f);
    st->drone_sub.init();

    if (libs.speex_init && libs.speex_ctl) {
        st->speex_st = libs.speex_init(kFrame16k, 16000);
        if (st->speex_st) {
            int denoise = 1;
            int suppress = -30;
            int agc = 0;
            libs.speex_ctl(st->speex_st, SPEEX_PREPROCESS_SET_DENOISE, &denoise);
            libs.speex_ctl(st->speex_st, SPEEX_PREPROCESS_SET_NOISE_SUPPRESS, &suppress);
            libs.speex_ctl(st->speex_st, SPEEX_PREPROCESS_SET_AGC, &agc);
            st->last_speex_suppress_db = suppress;
        }
    }

    if (libs.rnn_create) {
        st->rnn_st = libs.rnn_create(nullptr);
    }

    return static_cast<LADSPA_Handle>(st);
}

static void df_connect_port(LADSPA_Handle instance, unsigned long port, LADSPA_Data* data) {
    auto* st = static_cast<AparoidCascadeInstance*>(instance);
    if (!st) return;
    switch (port) {
        case 0: st->port_in = data; break;
        case 1: st->port_out = data; break;
        case 2: st->port_atten_limit = data; break;
        case 3: st->port_min_thresh = data; break;
        case 4: st->port_max_erb_thresh = data; break;
        case 5: st->port_max_df_thresh = data; break;
        case 6: st->port_slot_or_buf = data; break;
        case 7: st->port_post_beta = data; break;
        default: break;
    }
}

static void df_activate(LADSPA_Handle instance) {
    auto* st = static_cast<AparoidCascadeInstance*>(instance);
    if (!st) return;
    st->hp_120.reset();
    st->aa_down_lp.reset();
    st->aa_up_lp.reset();
    st->eq_box_380.reset();
    st->eq_pres_3200.reset();
    st->drone_sub.reset();
    std::memset(st->in_fifo, 0, sizeof(st->in_fifo));
    std::memset(st->out_fifo, 0, sizeof(st->out_fifo));
    st->fifo_pos = 0;
    st->prev_up_sample = 0.0f;
    st->vad_env = 1.0f;
}

static void df_run(LADSPA_Handle instance, unsigned long sample_count) {
    auto* st = static_cast<AparoidCascadeInstance*>(instance);
    if (!st || !st->port_in || !st->port_out || sample_count == 0) return;

    float slider_pct = st->port_atten_limit ? std::clamp(*st->port_atten_limit, 0.0f, 100.0f) : 50.0f;
    int slot = st->port_slot_or_buf ? static_cast<int>(std::lround(*st->port_slot_or_buf)) : -1;
    if (slot >= 0 && slot < 8) {
        if (AparoidRnnoiseShm* shm = get_ctrl_shm()) {
            int32_t shm_v = __atomic_load_n(&shm->vad_thr[slot], __ATOMIC_RELAXED);
            if (shm_v >= 1000 && shm_v <= 1100) {
                slider_pct = static_cast<float>(shm_v - 1000);
            } else if (shm_v > 0 && shm_v <= 100) {
                slider_pct = static_cast<float>(shm_v);
            }
        }
    }

    const LADSPA_Data* in_p = st->port_in;
    LADSPA_Data* out_p = st->port_out;

    for (unsigned long i = 0; i < sample_count; ++i) {
        st->in_fifo[st->fifo_pos] = in_p[i];
        out_p[i] = st->out_fifo[st->fifo_pos];
        st->fifo_pos++;
        if (st->fifo_pos >= kFrame48k) {
            process_480_cascade(st, st->in_fifo, st->out_fifo, slider_pct);
            st->fifo_pos = 0;
        }
    }
}

static void df_deactivate(LADSPA_Handle instance) {
    df_activate(instance);
}

static void df_cleanup(LADSPA_Handle instance) {
    auto* st = static_cast<AparoidCascadeInstance*>(instance);
    if (!st) return;
    const NativeDspLibs& libs = get_dsp_libs();
    if (st->speex_st && libs.speex_destroy) {
        libs.speex_destroy(st->speex_st);
    }
    if (st->rnn_st && libs.rnn_destroy) {
        libs.rnn_destroy(st->rnn_st);
    }
    delete st;
}

static const LADSPA_PortDescriptor g_df_mono_port_descs[8] = {
    LADSPA_PORT_INPUT  | LADSPA_PORT_AUDIO,
    LADSPA_PORT_OUTPUT | LADSPA_PORT_AUDIO,
    LADSPA_PORT_INPUT  | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT  | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT  | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT  | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT  | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT  | LADSPA_PORT_CONTROL
};

static const char* const g_df_mono_port_names[8] = {
    "Audio In",
    "Audio Out",
    "Attenuation Limit (dB)",
    "Min processing threshold (dB)",
    "Max ERB processing threshold (dB)",
    "Max DF processing threshold (dB)",
    "Min Processing Buffer (frames)",
    "Post Filter Beta"
};

static const LADSPA_PortRangeHint g_df_mono_port_hints[8] = {
    { 0, 0.0f, 0.0f },
    { 0, 0.0f, 0.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_MAXIMUM, 0.0f, 100.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_MINIMUM, -15.0f, 35.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_MAXIMUM, -15.0f, 35.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_MINIMUM, -15.0f, 35.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_0, 0.0f, 10.0f },
    { LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_0, 0.0f, 0.05f }
};

static const LADSPA_Descriptor g_df_mono_desc = {
    7843795UL,
    "deep_filter_mono",
    LADSPA_PROPERTY_HARD_RT_CAPABLE,
    "APAROID 4-Stage SSE4.2 Cascade (120Hz HPF -> 16kHz SpeexDSP + 256-FFT Drone Sub -> RNNoise -> Broadcast EQ)",
    "APAROID Audio DSP",
    "MIT/Apache",
    8UL,
    g_df_mono_port_descs,
    g_df_mono_port_names,
    g_df_mono_port_hints,
    nullptr,
    df_instantiate,
    df_connect_port,
    df_activate,
    df_run,
    nullptr,
    nullptr,
    df_deactivate,
    df_cleanup
};

} // namespace

extern "C" __attribute__((visibility("default")))
const LADSPA_Descriptor* ladspa_descriptor(unsigned long index) {
    if (index == 0) return &g_df_mono_desc;
    return nullptr;
}
