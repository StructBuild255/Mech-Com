#!/usr/bin/env bash
set -euo pipefail

# Build Mech-Com Real-Time UDP Opus Mix-Minus Daemon (mech-comd) & DSP test
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ABI_ROOT="${MECH_ABI_DIR:-$REPO_ROOT/../Mech-ABI}"

if [ ! -d "$ABI_ROOT/source/mech/abi" ]; then
    echo "[FAIL] Mech-ABI not found at $ABI_ROOT" >&2
    exit 1
fi

cd "$SCRIPT_DIR"
mkdir -p "$REPO_ROOT/bin"

OPUS_LIB="-L=-lopus"
PULSE_SIMPLE_LIB="-L=-lpulse-simple"
PULSE_LIB="-L=-lpulse"

ARCH_MULTI="$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || echo x86_64-linux-gnu)"
if [ -e "/usr/lib/${ARCH_MULTI}/libopus.so.0" ] && [ ! -e "/usr/lib/${ARCH_MULTI}/libopus.so" ]; then
    OPUS_LIB="-L=/usr/lib/${ARCH_MULTI}/libopus.so.0"
fi
if [ -e "/usr/lib/${ARCH_MULTI}/libpulse-simple.so.0" ] && [ ! -e "/usr/lib/${ARCH_MULTI}/libpulse-simple.so" ]; then
    PULSE_SIMPLE_LIB="-L=/usr/lib/${ARCH_MULTI}/libpulse-simple.so.0"
fi
if [ -e "/usr/lib/${ARCH_MULTI}/libpulse.so.0" ] && [ ! -e "/usr/lib/${ARCH_MULTI}/libpulse.so" ]; then
    PULSE_LIB="-L=/usr/lib/${ARCH_MULTI}/libpulse.so.0"
fi

echo "[BUILD] Compiling bin/mech-comd with ldc2 -O3 -release -boundscheck=on (Atom-safe baseline x86-64, linked to Mech-ABI)..."
ldc2 -O3 -release -boundscheck=on -wi \
    -mcpu=x86-64 -mattr=-avx,-avx2,-bmi,-bmi2,-fma,-lzcnt \
    -I="$ABI_ROOT/source" \
    "$ABI_ROOT/source/mech/abi/package.d" \
    "$ABI_ROOT/source/mech/abi/shm.d" \
    "$ABI_ROOT/source/mech/abi/io_shm.d" \
    "$ABI_ROOT/source/mech/abi/intercom.d" \
    "$ABI_ROOT/source/mech/abi/motion.d" \
    src/mech_comd.d \
    "$OPUS_LIB" \
    "$PULSE_SIMPLE_LIB" \
    "$PULSE_LIB" \
    -L=-lpthread \
    -L=-lm \
    -of="$REPO_ROOT/bin/mech-comd"

RNNOISE_A="${RNNOISE_A:-}"
if [ -z "$RNNOISE_A" ]; then
    if [ -f "/usr/lib/${ARCH_MULTI}/librnnoise.a" ]; then
        RNNOISE_A="/usr/lib/${ARCH_MULTI}/librnnoise.a"
    elif [ -f "$REPO_ROOT/vendor/rnnoise/.libs/librnnoise.a" ]; then
        RNNOISE_A="$REPO_ROOT/vendor/rnnoise/.libs/librnnoise.a"
    fi
fi

if [ -n "$RNNOISE_A" ] && [ -f "$RNNOISE_A" ]; then
    echo "[BUILD] Compiling bin/test_voice_pipe against $RNNOISE_A..."
    ldc2 -O3 -ffast-math -wi \
        src/voice_pipe.d \
        src/test_voice_pipe.d \
        "$RNNOISE_A" \
        -L=-lm \
        -of="$REPO_ROOT/bin/test_voice_pipe"
fi

rm -f "$REPO_ROOT/bin/"*.o
ln -sf mech-comd "$REPO_ROOT/bin/mech-voice"
ln -sf mech-comd "$REPO_ROOT/bin/aparoid-udp-hub"
echo "[OK] Built $(realpath "$REPO_ROOT/bin/mech-comd") (aliases: mech-voice, aparoid-udp-hub)"
