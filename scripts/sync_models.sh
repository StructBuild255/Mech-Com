#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MODELS_DIR="${MODELS_DIR:-$REPO_ROOT/models}"
mkdir -p "$MODELS_DIR"

WANT_RNNOISE=0
WANT_VOSK=0
if [ "$#" -eq 0 ]; then
    WANT_RNNOISE=1
fi
for arg in "$@"; do
    case "$arg" in
        --rnnoise) WANT_RNNOISE=1 ;;
        --vosk)    WANT_VOSK=1 ;;
        --all)     WANT_RNNOISE=1; WANT_VOSK=1 ;;
    esac
done

if [ "$WANT_RNNOISE" -eq 1 ]; then
    RN_SHA="0a8755f8e2d834eff6a54714ecc7d75f9932e845df35f8b59bc52a7cfe6e8b37"
    RN_TAR="$MODELS_DIR/rnnoise_data-${RN_SHA}.tar.gz"
    if [ ! -f "$RN_TAR" ]; then
        curl -fL --retry 3 -o "$RN_TAR" "https://media.xiph.org/rnnoise/models/rnnoise_data-${RN_SHA}.tar.gz"
    fi
    echo "${RN_SHA}  ${RN_TAR}" | sha256sum -c -
    echo "[MODELS] Verified RNNoise v0.2 model archive: $RN_TAR"
fi

if [ "$WANT_VOSK" -eq 1 ]; then
    VOSK_ZIP="$MODELS_DIR/vosk-model-small-en-us-0.15.zip"
    VOSK_SHA="30f26242c4eb449f948e42cb302dd7a686cb29a3423a8367f99ff41780942498"
    if [ ! -f "$VOSK_ZIP" ]; then
        curl -fL --retry 3 -o "$VOSK_ZIP" "https://alphacephei.com/vosk/models/vosk-model-small-en-us-0.15.zip"
    fi
    echo "${VOSK_SHA}  ${VOSK_ZIP}" | sha256sum -c -
    unzip -q -o "$VOSK_ZIP" -d "$MODELS_DIR"
    echo "[MODELS] Verified & extracted Vosk STT model into $MODELS_DIR/vosk-model-small-en-us-0.15"
fi
