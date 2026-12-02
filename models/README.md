# External STT, TTS & Audio Cleaning Model Weights (`Mech-Com`)

Binary neural weights (`*.onnx`, `*.bin`, `*.tar.gz`, `models/vosk-*`) are excluded from Git and fetched on demand via `./scripts/sync_models.sh`.

## 1. Vosk Offline Speech-to-Text (`PKT_TEXT_UTF8` / PTT Voice Engine)
- **Target Path:** `models/vosk-model-small-en-us-0.15/`
- **Upstream Archive:** `https://alphacephei.com/vosk/models/vosk-model-small-en-us-0.15.zip`
- **SHA-256 Checksum:** `30f26242c4eb449f948e42cb302dd7a686cb29a3423a8367f99ff41780942498`

## 2. Piper Offline Neural TTS (Voice Readback / Prompts)
- **Target Path:** `models/piper/en_US-lessac-medium.onnx` (+ `.onnx.json`)
- **Upstream Base:** `https://huggingface.co/rhasspy/piper-voices/resolve/v1.0.0/en/en_US/lessac/medium/`

## 3. RNNoise v0.2 Weights (Host Reference DSP / `test_voice_pipe`)
- **Upstream Repository Pin:** `https://github.com/xiph/rnnoise.git` (`70f1d256acd4b34a572f999a05c87bf00b67730d`)
- **Target Archive:** `models/rnnoise_data-0a8755f8e2d834eff6a54714ecc7d75f9932e845df35f8b59bc52a7cfe6e8b37.tar.gz`
- **Upstream Archive:** `https://media.xiph.org/rnnoise/models/rnnoise_data-0a8755f8e2d834eff6a54714ecc7d75f9932e845df35f8b59bc52a7cfe6e8b37.tar.gz`
- **SHA-256 Checksum:** `0a8755f8e2d834eff6a54714ecc7d75f9932e845df35f8b59bc52a7cfe6e8b37`
- **Legacy v0.1.1 Archive (Reference):** `rnnoise_data-0b50c45.tar.gz` (`4ac81c5c0884ec4bd5907026aaae16209b7b76cd9d7f71af582094a2f98f4b43`)

## Sync Usage
```bash
./scripts/sync_models.sh --rnnoise
./scripts/sync_models.sh --vosk
```
