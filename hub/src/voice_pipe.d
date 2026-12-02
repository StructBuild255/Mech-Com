module voice_pipe;

import core.atomic : atomicLoad, atomicStore, MemoryOrder;
import core.stdc.math : cosf, sinf, sqrtf, powf, tanhf, fabsf, fmaxf;
import core.stdc.string : memset, memcpy, memmove;

version (LDC) {
    import ldc.intrinsics : llvm_sqrt;
    pragma(inline, true) private float fastSqrt(float x) @nogc nothrow pure {
        return llvm_sqrt(x);
    }
} else {
    pragma(inline, true) private float fastSqrt(float x) @nogc nothrow {
        return sqrtf(x);
    }
}

enum float kPi          = 3.14159265358979323846f;
enum int   kSampleRate  = 48_000;
enum int   kFrameSamps  = 480;  // 10.0 ms @ 48 kHz
enum int   kFftSize     = 1024; // 21.33 ms @ 48 kHz (46.875 Hz bin spacing)
enum int   kFftLog2     = 10;
enum int   kFftHop      = 480;  // 10.0 ms hop (1 hop per 10 ms frame, 53.125% Hann COLA overlap)
enum int   kNumBins     = (kFftSize / 2) + 1; // 513 bins

enum uint STAGE_DRONE   = 1u << 0; // Stage 1: 120Hz HPF + 60/120/180Hz Notches + 1024-FFT Stationary Drone Subtractor
enum uint STAGE_RNNOISE = 1u << 1; // Stage 2: RNNoise Neural Denoiser + Smooth Downward Expander (-45 dB floor)
enum uint STAGE_CLARITY = 1u << 2; // Stage 3: 280Hz De-Mud + 3.2kHz Presence Lift + RMS Leveler & -1 dBFS Soft Limiter
enum uint STAGE_ALL     = STAGE_DRONE | STAGE_RNNOISE | STAGE_CLARITY;

extern (C) @nogc nothrow {
    struct DenoiseState;
    DenoiseState* rnnoise_create(void* model);
    void rnnoise_destroy(DenoiseState* st);
    float rnnoise_process_frame(DenoiseState* st, float* out_, const(float)* in_);
}

/// Direct-Form II Transposed Biquad Filter (@nogc nothrow, zero allocations, denormal-safe).
struct Biquad {
    float b0 = 1.0f, b1 = 0.0f, b2 = 0.0f;
    float a1 = 0.0f, a2 = 0.0f;
    float z1 = 0.0f, z2 = 0.0f;

    void reset() @nogc nothrow pure {
        z1 = 0.0f;
        z2 = 0.0f;
    }

    void setHighpass(float fs, float f0, float Q) @nogc nothrow {
        float w0    = 2.0f * kPi * f0 / fs;
        float cosw  = cosf(w0);
        float sinw  = sinf(w0);
        float alpha = sinw / (2.0f * Q);
        float invA0 = 1.0f / (1.0f + alpha);
        b0 =  ((1.0f + cosw) * 0.5f) * invA0;
        b1 = (-(1.0f + cosw))        * invA0;
        b2 =  ((1.0f + cosw) * 0.5f) * invA0;
        a1 =  (-2.0f * cosw)         * invA0;
        a2 =   (1.0f - alpha)        * invA0;
    }

    void setNotch(float fs, float f0, float Q) @nogc nothrow {
        float w0    = 2.0f * kPi * f0 / fs;
        float cosw  = cosf(w0);
        float sinw  = sinf(w0);
        float alpha = sinw / (2.0f * Q);
        float invA0 = 1.0f / (1.0f + alpha);
        b0 =   1.0f           * invA0;
        b1 = (-2.0f * cosw)   * invA0;
        b2 =   1.0f           * invA0;
        a1 = (-2.0f * cosw)   * invA0;
        a2 =  (1.0f - alpha)  * invA0;
    }

    void setPeaking(float fs, float f0, float Q, float gainDb) @nogc nothrow {
        float A     = powf(10.0f, gainDb / 40.0f);
        float w0    = 2.0f * kPi * f0 / fs;
        float cosw  = cosf(w0);
        float sinw  = sinf(w0);
        float alpha = sinw / (2.0f * Q);
        float invA0 = 1.0f / (1.0f + alpha / A);
        b0 =  (1.0f + alpha * A) * invA0;
        b1 = (-2.0f * cosw)      * invA0;
        b2 =  (1.0f - alpha * A) * invA0;
        a1 = (-2.0f * cosw)      * invA0;
        a2 =  (1.0f - alpha / A) * invA0;
    }

    pragma(inline, true)
    float process(float x) @nogc nothrow pure {
        float y = b0 * x + z1;
        z1 = b1 * x - a1 * y + z2;
        z2 = b2 * x - a2 * y;
        if (z1 > -1e-20f && z1 < 1e-20f) z1 = 0.0f;
        if (z2 > -1e-20f && z2 < 1e-20f) z2 = 0.0f;
        return y;
    }
}

/// 48 kHz Overlap-Add Minimum-Statistics & Temporal-Variance Stationary Drone Subtractor.
/// Ported directly from aparoid_rnnoise_ladspa.cpp (StationaryDroneSubtractor), upgraded to
/// native 48 kHz (1024-pt radix-2 FFT, 46.875 Hz bin resolution, precomputed twiddle tables).
struct StationaryDroneSubtractor48k {
    float[kFftSize]      win;
    float[kFftSize]      winSq;
    ushort[kFftSize]     bitRev;
    float[kFftSize / 2]  twCos;
    float[kFftSize / 2]  twSin;

    float[kFftSize]      inHist;
    float[kFftSize * 2]  olaBuf;
    float[kFftSize * 2]  normBuf;

    float[kNumBins]      smoothPsd;
    float[kNumBins][6]   minSubwin;
    float[kNumBins]      noiseFloor;
    float[kNumBins]      envMean;
    float[kNumBins]      envVar;
    float[kNumBins]      prevGain;

    int   subwinIdx  = 0;
    int   hopCounter = 0;
    bool  seeded     = false;
    float alphaBase  = 3.22f;     // 1.4 + 2.8 * 0.65
    float floorGain  = 0.026607f; // -31.5 dB spectral floor

    void init(float strengthPct = 65.0f) @nogc nothrow {
        for (int i = 0; i < kFftSize; ++i) {
            float w  = 0.5f * (1.0f - cosf(2.0f * kPi * cast(float)i / cast(float)kFftSize));
            win[i]   = w;
            winSq[i] = w * w;
            int rev  = 0;
            int x    = i;
            for (int b = 0; b < kFftLog2; ++b) {
                rev = (rev << 1) | (x & 1);
                x >>= 1;
            }
            bitRev[i] = cast(ushort)rev;
        }
        for (int m = 0; m < kFftSize / 2; ++m) {
            float ang = -2.0f * kPi * cast(float)m / cast(float)kFftSize;
            twCos[m]  = cosf(ang);
            twSin[m]  = sinf(ang);
        }
        setStrength(strengthPct);
        reset();
    }

    void setStrength(float strengthPct) @nogc nothrow {
        float normSlider = strengthPct * 0.01f;
        if (normSlider < 0.0f) normSlider = 0.0f;
        if (normSlider > 1.0f) normSlider = 1.0f;
        alphaBase = 1.4f + 2.8f * normSlider;
        floorGain = powf(10.0f, (-12.0f - 30.0f * normSlider) / 20.0f);
    }

    void reset() @nogc nothrow {
        memset(inHist.ptr,     0, inHist.sizeof);
        memset(olaBuf.ptr,     0, olaBuf.sizeof);
        memset(normBuf.ptr,    0, normBuf.sizeof);
        memset(smoothPsd.ptr,  0, smoothPsd.sizeof);
        memset(minSubwin.ptr,  0, minSubwin.sizeof);
        memset(noiseFloor.ptr, 0, noiseFloor.sizeof);
        memset(envMean.ptr,    0, envMean.sizeof);
        memset(envVar.ptr,     0, envVar.sizeof);
        for (size_t k = 0; k < kNumBins; ++k) {
            prevGain[k] = 1.0f;
        }
        subwinIdx  = 0;
        hopCounter = 0;
        seeded     = false;
    }

    private void fft1024(ref float[kFftSize] re, ref float[kFftSize] im, bool inverse) const @nogc nothrow pure {
        for (int i = 0; i < kFftSize; ++i) {
            int j = bitRev[i];
            if (i < j) {
                float tr = re[i]; re[i] = re[j]; re[j] = tr;
                float ti = im[i]; im[i] = im[j]; im[j] = ti;
            }
        }
        // Stage 0 (len = 2): pure add/sub without twiddle multiplies
        for (int i = 0; i < kFftSize; i += 2) {
            float tr  = re[i + 1];
            float ti  = im[i + 1];
            re[i + 1] = re[i] - tr;
            im[i + 1] = im[i] - ti;
            re[i]    += tr;
            im[i]    += ti;
        }
        const float invSign = inverse ? -1.0f : 1.0f;
        for (int s = 1; s < kFftLog2; ++s) {
            const int len  = 2 << s;
            const int half = 1 << s;
            const int step = (kFftSize / 2) >> s;
            for (int i = 0; i < kFftSize; i += len) {
                for (int k = 0; k < half; ++k) {
                    const int m   = k * step;
                    const float wr = twCos[m];
                    const float wi = twSin[m] * invSign;
                    const int u   = i + k;
                    const int v   = u + half;
                    const float tr = re[v] * wr - im[v] * wi;
                    const float ti = re[v] * wi + im[v] * wr;
                    re[v] = re[u] - tr;
                    im[v] = im[u] - ti;
                    re[u] += tr;
                    im[u] += ti;
                }
            }
        }
        if (inverse) {
            enum float invN = 1.0f / cast(float)kFftSize;
            for (int i = 0; i < kFftSize; ++i) {
                re[i] *= invN;
            }
        }
    }

    private void processHop(const(float)* hopIn, float* hopOut) @nogc nothrow {
        memmove(inHist.ptr, inHist.ptr + kFftHop, (kFftSize - kFftHop) * float.sizeof);
        memcpy(inHist.ptr + (kFftSize - kFftHop), hopIn, kFftHop * float.sizeof);

        float[kFftSize] re = void;
        float[kFftSize] im = void;
        for (int i = 0; i < kFftSize; ++i) {
            re[i] = inHist[i] * win[i];
            im[i] = 0.0f;
        }
        fft1024(re, im, false);

        float[kNumBins] magSq = void;
        for (int k = 0; k < kNumBins; ++k) {
            magSq[k] = re[k] * re[k] + im[k] * im[k] + 1e-12f;
        }

        if (!seeded) {
            seeded = true;
            for (int k = 0; k < kNumBins; ++k) {
                float p = magSq[k];
                smoothPsd[k]  = p;
                noiseFloor[k] = p;
                envMean[k]    = fastSqrt(p);
                envVar[k]     = 0.0f;
                for (int s = 0; s < 6; ++s) {
                    minSubwin[s][k] = p;
                }
            }
        }

        hopCounter++;
        if ((hopCounter % 7) == 0) { // Rotate minimum-statistics subwindow every 70 ms (7 x 10 ms hops)
            subwinIdx = (subwinIdx + 1) % 6;
            for (int k = 0; k < kNumBins; ++k) {
                minSubwin[subwinIdx][k] = smoothPsd[k];
            }
        }

        float[kNumBins] gains = void;
        gains[0] = 0.0f; // Suppress DC

        const float aBase = alphaBase;
        const float fGain = floorGain;

        for (int k = 1; k < kNumBins; ++k) {
            float p   = magSq[k];
            float amp = fastSqrt(p);
            smoothPsd[k] = 0.45f * smoothPsd[k] + 0.55f * p;

            // Normalized temporal modulation variance: steady motor/chainsaw harmonics exhibit relVar < 0.18
            float diff   = amp - envMean[k];
            envMean[k]  += 0.15f * diff;
            envVar[k]    = 0.85f * envVar[k] + 0.15f * (diff * diff);
            float relVar = envVar[k] / (envMean[k] * envMean[k] + 1e-12f);

            if (smoothPsd[k] < minSubwin[subwinIdx][k]) {
                minSubwin[subwinIdx][k] = smoothPsd[k];
            }
            float pMin = minSubwin[0][k];
            for (int s = 1; s < 6; ++s) {
                if (minSubwin[s][k] < pMin) pMin = minSubwin[s][k];
            }

            if (p < noiseFloor[k]) {
                noiseFloor[k] = 0.30f * noiseFloor[k] + 0.70f * p;
            } else if (relVar < 0.18f) {
                noiseFloor[k] = 0.85f * noiseFloor[k] + 0.15f * smoothPsd[k];
            } else {
                noiseFloor[k] = fmaxf(pMin * 1.35f, noiseFloor[k] * 1.006f);
            }

            float estNoise = fmaxf(pMin * 1.35f, noiseFloor[k]);
            float binAlpha = (relVar < 0.18f) ? (aBase * 1.35f) : aBase;
            float snrPost  = p / (estNoise + 1e-12f);
            float g        = 1.0f - fastSqrt(binAlpha / snrPost);
            if (g < fGain) g = fGain;
            if (g > 1.0f)  g = 1.0f;

            // Smooth bin gain across hops to eliminate musical noise
            g = 0.40f * prevGain[k] + 0.60f * g;
            prevGain[k] = g;
            gains[k]    = g;
        }

        for (int k = 1; k < kNumBins - 1; ++k) {
            float g = gains[k];
            re[k]            *= g;
            im[k]            *= g;
            re[kFftSize - k] *= g;
            im[kFftSize - k] *= g;
        }
        re[0] = 0.0f;
        im[0] = 0.0f;
        re[kFftSize / 2] *= gains[kNumBins - 1];
        im[kFftSize / 2] *= gains[kNumBins - 1];

        fft1024(re, im, true);

        for (int i = 0; i < kFftSize; ++i) {
            olaBuf[i]  += re[i] * win[i];
            normBuf[i] += winSq[i];
        }

        for (int i = 0; i < kFftHop; ++i) {
            hopOut[i] = (normBuf[i] > 1e-6f) ? (olaBuf[i] / normBuf[i]) : olaBuf[i];
        }

        enum size_t tailCount = (kFftSize * 2) - kFftHop;
        memmove(olaBuf.ptr,  olaBuf.ptr  + kFftHop, tailCount * float.sizeof);
        memmove(normBuf.ptr, normBuf.ptr + kFftHop, tailCount * float.sizeof);
        memset(olaBuf.ptr  + tailCount, 0, kFftHop * float.sizeof);
        memset(normBuf.ptr + tailCount, 0, kFftHop * float.sizeof);
    }

    void processFrame480(ref float[kFrameSamps] buf) @nogc nothrow {
        static assert(kFftHop == kFrameSamps);
        float[kFrameSamps] outBuf = void;
        processHop(buf.ptr, outBuf.ptr);
        memcpy(buf.ptr, outBuf.ptr, kFrameSamps * float.sizeof);
    }
}

/// Complete 3-Stage Zero-Allocation Voice Cleanup Pipe (@nogc nothrow).
struct VoicePipe {
    // Stage 1: Stationary Mechanical Drone Pre-Clean
    Biquad hp120;
    Biquad notch60;
    Biquad notch120;
    Biquad notch180;
    StationaryDroneSubtractor48k droneSub;

    // Stage 2: RNNoise + Smooth Multi-Mic Auto-Gate (-45 dB floor, 5ms attack, 150ms hold/release)
    DenoiseState* rnnState = null;
    float gateEnv          = 0.0056234133f; // Start quietly at -45 dB floor
    int   gateHoldSamples  = 0;

    // Stage 3: Earcup De-Mud (280 Hz), Presence Lift (3.2 kHz) & Broadcast Leveler (-1 dBFS ceiling)
    Biquad eqDemud280;
    Biquad eqPres3200;
    float  rmsEnv      = 0.02f;
    float  compGainEnv = 1.0f;

    // Atomic live controls & UI telemetry
    shared uint  stageMask    = STAGE_ALL;
    shared float lastVadProb  = 0.0f;
    shared uint  lastGateOpen = 0;

    enum float kGateFloor      = 0.0056234133f; // -45.0 dB
    enum float kGateAttackCoef = 0.00954f;      // Reaches 90% open in 5.0 ms (240 samples @ 48kHz)
    enum int   kGateHoldSamps  = 2880;          // 60 ms hold before 90 ms release (= 150 ms total hold/release)
    enum float kGateRelCoef    = 0.000958f;     // Smooth 90 ms exponential release to -45 dB floor

    enum float kLimitKnee = 0.72f;
    enum float kLimitCeil = 0.89125094f; // -1.00 dBFS
    enum float kLimitSpan = kLimitCeil - kLimitKnee;

    bool init(float droneStrengthPct = 65.0f) @nogc nothrow {
        const float fs = cast(float)kSampleRate;
        hp120.setHighpass(fs, 120.0f, 0.70710678f);
        notch60.setNotch(fs, 60.0f, 8.0f);
        notch120.setNotch(fs, 120.0f, 10.0f);
        notch180.setNotch(fs, 180.0f, 12.0f);
        droneSub.init(droneStrengthPct);

        eqDemud280.setPeaking(fs, 280.0f, 1.15f, -4.0f);
        eqPres3200.setPeaking(fs, 3200.0f, 1.0f, 4.0f);

        if (rnnState is null) {
            rnnState = rnnoise_create(null);
        }
        resetState();
        return rnnState !is null;
    }

    void cleanup() @nogc nothrow {
        if (rnnState !is null) {
            rnnoise_destroy(rnnState);
            rnnState = null;
        }
    }

    void resetState() @nogc nothrow {
        hp120.reset();
        notch60.reset();
        notch120.reset();
        notch180.reset();
        droneSub.reset();
        eqDemud280.reset();
        eqPres3200.reset();
        gateEnv         = kGateFloor;
        gateHoldSamples = 0;
        rmsEnv          = 0.02f;
        compGainEnv     = 1.0f;
        atomicStore!(MemoryOrder.rel)(lastVadProb, 0.0f);
        atomicStore!(MemoryOrder.rel)(lastGateOpen, 0u);
    }

    uint getStageMask() const @nogc nothrow {
        return atomicLoad!(MemoryOrder.acq)(stageMask);
    }

    void setStageMask(uint mask) @nogc nothrow {
        atomicStore!(MemoryOrder.rel)(stageMask, mask & STAGE_ALL);
    }

    uint toggleStage(uint stageBit) @nogc nothrow {
        uint cur = atomicLoad!(MemoryOrder.acq)(stageMask);
        uint next = (cur ^ stageBit) & STAGE_ALL;
        atomicStore!(MemoryOrder.rel)(stageMask, next);
        return next;
    }

    /// Process a single 10 ms (480-sample @ 48 kHz) mono frame in-place with zero GC allocations.
    void processFrame(ref float[kFrameSamps] frame) @nogc nothrow {
        const uint mask = atomicLoad!(MemoryOrder.acq)(stageMask);

        // Sanitize input against NaN / Inf
        for (size_t i = 0; i < kFrameSamps; ++i) {
            float x = frame[i];
            if (!(x == x) || x > 8.0f || x < -8.0f) {
                frame[i] = 0.0f;
            }
        }

        // ====================================================================
        // STAGE 1: Stationary Mechanical Drone Pre-Clean
        // ====================================================================
        if (mask & STAGE_DRONE) {
            for (size_t i = 0; i < kFrameSamps; ++i) {
                float s = hp120.process(frame[i]);
                s = notch60.process(s);
                s = notch120.process(s);
                s = notch180.process(s);
                frame[i] = s;
            }
            droneSub.processFrame480(frame);
        }

        // ====================================================================
        // STAGE 2: RNNoise + Smooth Multi-Mic Auto-Gate
        // ====================================================================
        float vadProb = 1.0f;
        bool gateOpenNow = true;
        if ((mask & STAGE_RNNOISE) && (rnnState !is null)) {
            float[kFrameSamps] rnnIn  = void;
            float[kFrameSamps] rnnOut = void;
            for (size_t i = 0; i < kFrameSamps; ++i) {
                float s = frame[i] * 32768.0f;
                if (s >  32767.0f) s =  32767.0f;
                if (s < -32768.0f) s = -32768.0f;
                rnnIn[i] = s;
            }
            vadProb = rnnoise_process_frame(rnnState, rnnOut.ptr, rnnIn.ptr);
            if (!(vadProb == vadProb)) vadProb = 0.0f;

            // Compute frame speech activity target for downward expander
            float speechDrive = 0.0f;
            if (vadProb >= 0.30f) {
                speechDrive = 1.0f;
                gateHoldSamples = kGateHoldSamps;
            } else if (vadProb >= 0.10f) {
                float t = (vadProb - 0.10f) * 5.0f; // 0..1 soft knee
                speechDrive = kGateFloor + (1.0f - kGateFloor) * (t * t);
            } else {
                speechDrive = kGateFloor;
            }

            enum float invPcmScale = 1.0f / 32768.0f;
            for (size_t i = 0; i < kFrameSamps; ++i) {
                float targetG = speechDrive;
                if (vadProb < 0.30f && gateHoldSamples > 0) {
                    gateHoldSamples--;
                    targetG = 1.0f;
                }
                if (targetG > gateEnv) {
                    gateEnv += kGateAttackCoef * (targetG - gateEnv);
                } else {
                    gateEnv += kGateRelCoef * (targetG - gateEnv);
                }
                frame[i] = (rnnOut[i] * invPcmScale) * gateEnv;
            }
            gateOpenNow = (vadProb >= 0.25f) || (gateEnv > 0.15f);
        } else {
            gateEnv = 1.0f;
            gateHoldSamples = 0;
            vadProb = (mask & STAGE_RNNOISE) ? 0.0f : 1.0f;
            gateOpenNow = true;
        }

        atomicStore!(MemoryOrder.rel)(lastVadProb, vadProb);
        atomicStore!(MemoryOrder.rel)(lastGateOpen, gateOpenNow ? 1u : 0u);

        // ====================================================================
        // STAGE 3: Earcup De-Mud, Presence EQ & Broadcast Leveler (-1 dBFS)
        // ====================================================================
        if (mask & STAGE_CLARITY) {
            float sumSq = 0.0f;
            for (size_t i = 0; i < kFrameSamps; ++i) {
                float y = eqDemud280.process(frame[i]);
                y = eqPres3200.process(y);
                frame[i] = y;
                sumSq += y * y;
            }
            float frameRms = fastSqrt(sumSq / cast(float)kFrameSamps + 1e-12f);

            // Smooth RMS envelope (15 ms attack, 120 ms release across 10 ms frames)
            if (frameRms > rmsEnv) {
                rmsEnv = 0.51f * rmsEnv + 0.49f * frameRms;
            } else {
                rmsEnv = 0.92f * rmsEnv + 0.08f * frameRms;
            }

            // Speech-aware broadcast leveler: target -16 dBFS (0.1585), never boost noise floor < -38 dBFS
            float targetGain = 1.0f;
            enum float kTargetRms  = 0.15848932f; // -16.0 dBFS
            enum float kNoiseKnee  = 0.01258925f; // -38.0 dBFS
            enum float kMaxMakeup  = 2.66072506f; // +8.5 dB max upward boost

            if (rmsEnv > kNoiseKnee && gateEnv > 0.12f) {
                // 3:1 gentle broadcast compression / leveling ratio: gain = (target / env)^(2/3)
                float ratio = kTargetRms / (rmsEnv + 1e-6f);
                float rawG  = powf(ratio, 0.6666667f);
                if (rawG > kMaxMakeup) rawG = kMaxMakeup;
                if (rawG < 0.25f)      rawG = 0.25f;

                // Smoothly blend in upward gain above -38 dBFS so whisper-to-silence transitions never pump
                if (rawG > 1.0f && rmsEnv < 0.035f) {
                    float w = (rmsEnv - kNoiseKnee) / (0.035f - kNoiseKnee);
                    if (w < 0.0f) w = 0.0f;
                    if (w > 1.0f) w = 1.0f;
                    targetGain = 1.0f + w * (rawG - 1.0f);
                } else {
                    targetGain = rawG;
                }
            } else if (rmsEnv > kTargetRms) {
                // Always compress loud peaks even if Stage 2 gate is bypassed
                float rawG = powf(kTargetRms / (rmsEnv + 1e-6f), 0.6666667f);
                if (rawG < 0.25f) rawG = 0.25f;
                targetGain = rawG;
            }

            for (size_t i = 0; i < kFrameSamps; ++i) {
                compGainEnv += 0.005f * (targetGain - compGainEnv);
                float y = frame[i] * compGainEnv;

                // C1-continuous tanh soft-knee limiter with strict -1.0 dBFS (0.891251) ceiling
                if (y > kLimitKnee) {
                    y = kLimitKnee + kLimitSpan * tanhf((y - kLimitKnee) / kLimitSpan);
                } else if (y < -kLimitKnee) {
                    y = -kLimitKnee - kLimitSpan * tanhf((-y - kLimitKnee) / kLimitSpan);
                }
                if (!(y == y)) y = 0.0f;
                if (y >  kLimitCeil) y =  kLimitCeil;
                if (y < -kLimitCeil) y = -kLimitCeil;
                frame[i] = y;
            }
        } else {
            // Even when Stage 3 EQ/Leveler is toggled off for A/B testing, ensure finite samples
            for (size_t i = 0; i < kFrameSamps; ++i) {
                float y = frame[i];
                if (!(y == y)) y = 0.0f;
                if (y >  1.0f) y =  1.0f;
                if (y < -1.0f) y = -1.0f;
                frame[i] = y;
            }
        }
    }
}
