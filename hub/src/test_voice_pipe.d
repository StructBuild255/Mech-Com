module test_voice_pipe;

import core.stdc.stdio : printf, fopen, fwrite, fclose, FILE;
import core.stdc.math : sinf, cosf, sqrtf, log10f, fabsf, powf;
import core.sys.posix.time : clock_gettime, timespec, CLOCK_MONOTONIC;
import voice_pipe;

private ulong monoNs() @nogc nothrow {
    timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return cast(ulong)ts.tv_sec * 1_000_000_000UL + cast(ulong)ts.tv_nsec;
}

align(1) struct WavHeader {
align(1):
    char[4] riff      = ['R', 'I', 'F', 'F'];
    uint    chunkSize = 0;
    char[4] wave      = ['W', 'A', 'V', 'E'];
    char[4] fmt       = ['f', 'm', 't', ' '];
    uint    fmtSize   = 16;
    ushort  audioFmt  = 1; // PCM16
    ushort  numCh     = 1;
    uint    sampleRate = 48_000;
    uint    byteRate  = 96_000;
    ushort  blockAlign = 2;
    ushort  bitsPerSample = 16;
    char[4] data      = ['d', 'a', 't', 'a'];
    uint    dataSize  = 0;
}
static assert(WavHeader.sizeof == 44);

private bool writeMonoWav16(const(char)* path, const(float)[] samples) @nogc nothrow {
    FILE* fp = fopen(path, "wb");
    if (fp is null) return false;
    uint dataBytes = cast(uint)(samples.length * short.sizeof);
    WavHeader hdr;
    hdr.dataSize  = dataBytes;
    hdr.chunkSize = 36 + dataBytes;
    fwrite(&hdr, WavHeader.sizeof, 1, fp);

    short[480] chunk = void;
    size_t pos = 0;
    while (pos < samples.length) {
        size_t n = samples.length - pos;
        if (n > 480) n = 480;
        for (size_t i = 0; i < n; ++i) {
            float v = samples[pos + i];
            if (v >  1.0f) v =  1.0f;
            if (v < -1.0f) v = -1.0f;
            chunk[i] = cast(short)(v * 32767.0f);
        }
        fwrite(chunk.ptr, short.sizeof, n, fp);
        pos += n;
    }
    fclose(fp);
    return true;
}

/// Fast deterministic xorshift32 PRNG for repeatable broadband shop noise.
private float nextWhite(ref uint rng) @nogc nothrow pure {
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return (cast(float)(rng & 0x00FF_FFFF) / cast(float)0x0080_0000) - 1.0f;
}

int main() {
    enum size_t kNumFrames   = 600; // 6.0 seconds @ 48 kHz (600 x 10 ms frames)
    enum size_t kTotalSamps  = kNumFrames * kFrameSamps;

    auto cleanSpeech = new float[](kTotalSamps);
    auto rawNoisy    = new float[](kTotalSamps);
    auto outCleaned  = new float[](kTotalSamps);
    auto frameUs     = new double[](kNumFrames);

    // Synthesize realistic formant-voiced speech (1.5s .. 4.5s) + heavy motor drone + broadband shop noise (0.0s .. 6.0s)
    Biquad f1, f2, f3, fricBp, pinkLp;
    f1.setPeaking(48_000.0f, 520.0f,  4.5f, 14.0f);
    f2.setPeaking(48_000.0f, 1480.0f, 5.0f, 12.0f);
    f3.setPeaking(48_000.0f, 2850.0f, 4.5f, 10.0f);
    fricBp.setHighpass(48_000.0f, 2600.0f, 0.9f);
    pinkLp.setPeaking(48_000.0f, 350.0f, 0.7f, 6.0f);

    uint rng = 0xA9A2_01D1u;
    float glottalPhase = 0.0f;

    for (size_t i = 0; i < kTotalSamps; ++i) {
        float t = cast(float)i / 48_000.0f;

        // Heavy continuous stationary mechanical drone (60/120/180 Hz motor hum + 340/680/1020 Hz engine harmonics + broadband shop noise)
        float motorDrone =
              0.110f * sinf(2.0f * kPi *  60.0f * t)
            + 0.085f * sinf(2.0f * kPi * 120.0f * t + 0.4f)
            + 0.055f * sinf(2.0f * kPi * 180.0f * t + 1.1f)
            + 0.065f * sinf(2.0f * kPi * 340.0f * t + 0.7f)
            + 0.045f * sinf(2.0f * kPi * 680.0f * t + 1.9f)
            + 0.030f * sinf(2.0f * kPi * 1020.0f * t + 2.3f);
        float broadband = pinkLp.process(nextWhite(rng) * 0.045f);
        float totalNoise = motorDrone + broadband; // ~ -16.8 dBFS continuous heavy noise!

        // Natural speech bursts between 1.5s and 4.5s (alternating normal, whisper, and loud shout syllables)
        float speech = 0.0f;
        if (t >= 1.50f && t < 4.50f) {
            float sylRate = sinf(2.0f * kPi * 3.6f * (t - 1.50f));
            float sylEnv  = (sylRate > -0.15f) ? powf((sylRate + 0.15f) / 1.15f, 0.65f) : 0.0f;

            // Vary vocal effort across the 3 seconds: normal -> whisper -> loud shout
            float effort = 0.24f;
            if (t >= 2.50f && t < 3.40f) effort = 0.08f; // Quiet whisper
            else if (t >= 3.40f)         effort = 0.58f; // Loud shout near clipping when summed with noise

            float f0 = 138.0f + 24.0f * sinf(2.0f * kPi * 1.7f * t);
            glottalPhase += f0 / 48_000.0f;
            if (glottalPhase >= 1.0f) glottalPhase -= 1.0f;

            // Rich harmonic glottal excitation (harmonics 1..18) + consonant fricative burst at syllable onset
            float glottal = 0.0f;
            for (int h = 1; h <= 16; ++h) {
                glottal += (1.0f / cast(float)h) * sinf(2.0f * kPi * cast(float)h * glottalPhase);
            }
            glottal *= 0.28f;
            float fric = (sylRate > 0.75f) ? fricBp.process(nextWhite(rng) * 0.25f) : 0.0f;
            float v = f1.process(glottal) * 0.35f;
            v = f2.process(v) * 0.45f;
            v = f3.process(v) * 0.55f + fric;
            speech = v * sylEnv * effort;
        }

        cleanSpeech[i] = speech;
        float mixed = speech + totalNoise;
        if (mixed >  0.99f) mixed =  0.99f;
        if (mixed < -0.99f) mixed = -0.99f;
        rawNoisy[i] = mixed;
    }

    writeMonoWav16("/tmp/aparoid_synth_noisy_48k.wav", rawNoisy);

    VoicePipe pipe;
    if (!pipe.init(65.0f)) {
        printf("FAIL: VoicePipe.init() failed (rnnoise_create returned null)\n");
        return 1;
    }
    scope (exit) pipe.cleanup();

    // Warm up instruction/data caches for 5 frames, then reset state cleanly for exact benchmark
    {
        float[kFrameSamps] warm = 0.0f;
        for (int w = 0; w < 5; ++w) pipe.processFrame(warm);
        pipe.resetState();
    }

    size_t nanOrInfCount = 0;
    size_t clipCount     = 0;
    float  peakAbs       = 0.0f;

    for (size_t f = 0; f < kNumFrames; ++f) {
        float[kFrameSamps] frame = void;
        size_t base = f * kFrameSamps;
        for (size_t i = 0; i < kFrameSamps; ++i) {
            frame[i] = rawNoisy[base + i];
        }

        ulong t0 = monoNs();
        pipe.processFrame(frame);
        ulong t1 = monoNs();
        frameUs[f] = cast(double)(t1 - t0) / 1000.0;

        for (size_t i = 0; i < kFrameSamps; ++i) {
            float y = frame[i];
            outCleaned[base + i] = y;
            if (!(y == y) || y > 1e6f || y < -1e6f) {
                nanOrInfCount++;
            } else {
                float a = fabsf(y);
                if (a > peakAbs) peakAbs = a;
                if (a >= 0.999f) clipCount++;
            }
        }
    }

    writeMonoWav16("/tmp/aparoid_synth_clean_48k.wav", outCleaned);

    // Measure input & output power during pure noise windows (0.4s..1.45s and 4.85s..5.95s) vs active speech window (1.6s..4.4s)
    double inNoiseSq = 0.0, outNoiseSq = 0.0;
    size_t noiseCount = 0;
    double inActiveSq = 0.0, outActiveSq = 0.0, cleanSpeechSq = 0.0;
    size_t activeCount = 0;

    for (size_t i = 0; i < kTotalSamps; ++i) {
        float t = cast(float)i / 48_000.0f;
        if ((t >= 0.40f && t <= 1.45f) || (t >= 4.85f && t <= 5.95f)) {
            inNoiseSq  += cast(double)rawNoisy[i]   * cast(double)rawNoisy[i];
            outNoiseSq += cast(double)outCleaned[i] * cast(double)outCleaned[i];
            noiseCount++;
        } else if (t >= 1.60f && t <= 4.40f && fabsf(cleanSpeech[i]) > 0.015f) {
            inActiveSq    += cast(double)rawNoisy[i]    * cast(double)rawNoisy[i];
            outActiveSq   += cast(double)outCleaned[i]  * cast(double)outCleaned[i];
            cleanSpeechSq += cast(double)cleanSpeech[i] * cast(double)cleanSpeech[i];
            activeCount++;
        }
    }

    double inNoiseRms     = sqrtf(cast(float)(inNoiseSq / cast(double)noiseCount));
    double outNoiseRms    = sqrtf(cast(float)(outNoiseSq / cast(double)noiseCount));
    double cleanSpeechRms = sqrtf(cast(float)(cleanSpeechSq / cast(double)activeCount));
    double outActiveRms   = sqrtf(cast(float)(outActiveSq / cast(double)activeCount));

    double snrInDb   = 20.0 * log10f(cast(float)((cleanSpeechRms + 1e-9) / (inNoiseRms + 1e-9)));
    double snrOutDb  = 20.0 * log10f(cast(float)((outActiveRms   + 1e-9) / (outNoiseRms + 1e-9)));
    double snrGainDb = snrOutDb - snrInDb;
    double idleSupDb = 20.0 * log10f(cast(float)((inNoiseRms + 1e-9) / (outNoiseRms + 1e-9)));
    double peakDbfs  = 20.0 * log10f(peakAbs + 1e-9f);

    // Timing stats across all 600 frames
    double sumUs = 0.0, maxUs = 0.0;
    for (size_t f = 0; f < kNumFrames; ++f) {
        sumUs += frameUs[f];
        if (frameUs[f] > maxUs) maxUs = frameUs[f];
    }
    // Sort copy for median & p99
    auto sorted = frameUs.dup;
    for (size_t i = 0; i < sorted.length; ++i) {
        for (size_t j = i + 1; j < sorted.length; ++j) {
            if (sorted[j] < sorted[i]) {
                double tmp = sorted[i];
                sorted[i] = sorted[j];
                sorted[j] = tmp;
            }
        }
    }
    double meanUs   = sumUs / cast(double)kNumFrames;
    double medianUs = sorted[kNumFrames / 2];
    double p99Us    = sorted[cast(size_t)(kNumFrames * 99 / 100)];

    printf("=== APAROID 3-STAGE VOICE PIPE SYNTHETIC PROOF (48 kHz, 600 x 10ms frames) ===\n");
    printf("Input WAV          : /tmp/aparoid_synth_noisy_48k.wav\n");
    printf("Output WAV         : /tmp/aparoid_synth_clean_48k.wav\n");
    printf("Input Speech/Noise : SNR_in  = %+.2f dB (Idle noise RMS = %.5f)\n", snrInDb, inNoiseRms);
    printf("Cleaned Output     : SNR_out = %+.2f dB (Idle noise RMS = %.6f)\n", snrOutDb, outNoiseRms);
    printf("SNR Improvement    : %+.2f dB (Idle machinery attenuation = %.2f dB)\n", snrGainDb, idleSupDb);
    printf("Signal Integrity   : NaN/Inf = %zu | Clipped samples = %zu | Peak = %.4f (%.2f dBFS)\n",
           nanOrInfCount, clipCount, peakAbs, peakDbfs);
    printf("Latency / 10ms frm : mean = %.1f us | median = %.1f us | p99 = %.1f us | max = %.1f us (%.2f%% of 10,000 us budget)\n",
           meanUs, medianUs, p99Us, maxUs, (meanUs / 10_000.0) * 100.0);

    if (nanOrInfCount > 0 || clipCount > 0 || snrGainDb < 15.0) {
        printf("RESULT: FAIL\n");
        return 2;
    }
    printf("RESULT: PASS\n");
    return 0;
}
