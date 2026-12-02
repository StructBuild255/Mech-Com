# Aparoid Round 1: Proven 3-Stage DSP Math & UDP Mix-Minus Architecture

## 1. Phase 1 Audit of `aparoid-core` (`10.78.0.1`)

Inspected `src/aparoid_rnnoise_ladspa.cpp` (compiled as `bin/libaparoid_rnnoise_ladspa.so` / `bin/libdeep_filter_ladspa.so`), `src/aparoid_ch_worker.cpp`, and `Mech-Studio/dlang/source/shm_gvl.d`:

### Exact Filter Math & Constants Extracted from `aparoid-core`
1. **Framing:** `48,000 Hz` mono `float[480]` (`10.0 ms` frames; `2x 10 ms = 20.0 ms` `float[960]` per Opus VoIP UDP packet).
2. **Biquad Topology (`Direct-Form II Transposed`):**
   - Difference state equations:
     - `y = b0 * x + z1`
     - `z1 = b1 * x - a1 * y + z2`
     - `z2 = b2 * x - a2 * y`
   - **High-Pass Rumble Filter:** `f0 = 120.0 Hz`, `Q = 0.7071f` (`aparoid_rnnoise_ladspa.cpp:593`).
   - **Harmonic Hum / Alternator Notches:** Narrowband biquad notches at `60.0 Hz` (`Q = 8.0`), `120.0 Hz` (`Q = 10.0`), and `180.0 Hz` (`Q = 12.0`) to carve stationary generator/mains/motor fundamental & harmonics prior to STFT spectral subtraction.
3. **Overlap-Add Minimum-Statistics & Temporal-Variance Spectral Drone Subtractor (`aparoid_rnnoise_ladspa.cpp:282-446`):**
   - Hann window: `w[n] = 0.5 * (1 - cos(2 * pi * n / N))` with `w^2[n]` COLA normalization (`ola_buf[i] / norm_buf[i]`).
   - Operated natively at `48,000 Hz` (`N = 1024`, `hop = 240` samples = `5.0 ms`, 2 hops per `480`-sample `10 ms` frame, `46.875 Hz` bin spacing, preserving full `20 kHz` wired TRRS & wideband Bluetooth consonant bandwidth without `7.4 kHz` decimation loss).
   - Smoothed bin PSD: `smooth_psd[k] = 0.65f * smooth_psd[k] + 0.35f * mag_sq[k]`.
   - Temporal modulation discriminator (distinguishes steady mechanical engine/chainsaw/mower harmonics from modulated human speech):
     - `diff = amp - env_mean[k]`
     - `env_mean[k] += 0.08f * diff`
     - `env_var[k] = 0.92f * env_var[k] + 0.08f * (diff * diff)`
     - `rel_var = env_var[k] / (env_mean[k]^2 + 1e-12f)`
   - 6-subwindow minimum-statistics tracker (`min_subwin[6][k]`) rotating every `14` hops (`70 ms`, `420 ms` total span).
   - Steady-drone floor lock (`rel_var < 0.18f`):
     - If `p < noise_floor[k]`: `noise_floor[k] = 0.30f * noise_floor[k] + 0.70f * p`
     - Else if `rel_var < 0.18f`: `noise_floor[k] = 0.92f * noise_floor[k] + 0.08f * smooth_psd[k]`
     - Else: `noise_floor[k] = max(p_min * 1.35f, noise_floor[k] * 1.003f)`
   - Over-subtraction & spectral floor (`norm_slider = 0.65f` default):
     - `alpha_base = 1.4f + 2.8f * norm_slider` (`bin_alpha = 1.35f * alpha_base` when `rel_var < 0.18f`)
     - `floor_gain = 10^((-12.0f - 30.0f * norm_slider) / 20.0f)`
     - `g = clamp(1.0f - sqrt(bin_alpha / snr_post), floor_gain, 1.0f)`
     - Temporal anti-musical-noise smoothing: `g = 0.45f * prev_gain[k] + 0.55f * g`.
4. **Stage 2 — `RNNoise` + Smooth Multi-Mic Downward Expander (`aparoid_rnnoise_ladspa.cpp:553-577` + Beltpack Crew Mix Gate):**
   - Float scaling to PCM16 domain `[-32768.0f, 32767.0f]` -> `rnnoise_process_frame(st, out, in)` -> `/ 32768.0f`.
   - `vad_prob` (`0.0..1.0`) drives a smooth downward expander:
     - `5 ms` attack (`tau = 2.17 ms` -> reaches 90% open in `5.0 ms` at `48 kHz`)
     - `150 ms` hold + release (`60 ms` syllable hold = `2880` samples + `90 ms` smooth exponential release)
     - `-45 dB` (`0.00562341f`) attenuation floor when idle next to loud shop/field machinery.
5. **Stage 3 — Earcup De-Mud, Consonant Presence EQ & Broadcast Leveler (`aparoid_rnnoise_ladspa.cpp:578-598`):**
   - Closed-earmuff boxy mud cut: Peaking EQ `-4.0 dB @ 280.0 Hz` (`Q = 1.15`).
   - Consonant presence lift (`2.8–3.8 kHz` band): Peaking EQ `+4.0 dB @ 3200.0 Hz` (`Q = 1.0`, exact constant from `aparoid_rnnoise_ladspa.cpp:597`).
   - Smooth RMS speech envelope compressor (`-16 dBFS` target, gated below `-38 dBFS` so residual noise floor is never boosted, max `+9 dB` makeup, `3:1` compression ratio) + $C^1$-continuous `tanh` soft-knee broadcast limiter with strict `-1.0 dBFS` (`0.89125094f`) ceiling.

## 2. Legacy 4-Dongle BlueZ Retirement (`10.78.0.1`)
- Disabled `aparoid_ch_worker 0..3` spawning, `enforce_ud100_only_radios()`, `init_bluetooth_radios()`, `auto_adopt_connected_headsets()`, and `sync_intercom_loopbacks()` in legacy `aparoid-core/{hal.py,server.py}` and removed `bluetoothctl`/`hciconfig` `ExecStartPre` from `aparoid-web.service`.
- Preserved `MechStudio` (`:12000`), `/dev/shm/mech_gvl` (`1,637,632` bytes `MechShmLayout` v3), and `:11999/api/supervise` compatibility while moving channel telemetry (`ch0..ch3_online`, `ch0..ch3_mic_rms`, `online_headsets`, and Valkey `aparoid:ch:0..3`) to `aparoid-udp-hub` (`0.0.0.0:51999`).
