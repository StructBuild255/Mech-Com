#!/usr/bin/env bash
set -euo pipefail
umask 022

# ==============================================================================
# Mech-Com v1.2 Debian Package Builder & Deterministic Smoke Gate (amd64)
# Conforms strictly to PACKAGING_LAW_v1.2.md
# Outputs: dist/mech-com_0.3.1_amd64.deb (gitignored)
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ABI_ROOT="${MECH_ABI_DIR:-$REPO_ROOT/../Mech-ABI}"

PKG_NAME="mech-com"
VERSION="${DEB_VERSION:-0.3.3}"
ARCH="${DEB_ARCH:-amd64}"
DEB_FILENAME="${PKG_NAME}_${VERSION}_${ARCH}.deb"

WORK_DIR="$(mktemp -d /tmp/mech_com_deb_XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

STAGE_ROOT="$WORK_DIR/pkgroot"
VERIFY_DIR="$WORK_DIR/verify"

echo "[1/5] Running Mech-ABI contract gate & compiling mech-comd (ldc2 -O3 -release)..."
"$ABI_ROOT/scripts/test_abi.sh"

OPUS_LIB="-L=-lopus"
PULSE_SIMPLE_LIB="-L=-lpulse-simple"
PULSE_LIB="-L=-lpulse"
ARCH_MULTI="$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || echo x86_64-linux-gnu)"
[ -e "/usr/lib/${ARCH_MULTI}/libopus.so.0" ] && [ ! -e "/usr/lib/${ARCH_MULTI}/libopus.so" ] && OPUS_LIB="-L=/usr/lib/${ARCH_MULTI}/libopus.so.0"
[ -e "/usr/lib/${ARCH_MULTI}/libpulse-simple.so.0" ] && [ ! -e "/usr/lib/${ARCH_MULTI}/libpulse-simple.so" ] && PULSE_SIMPLE_LIB="-L=/usr/lib/${ARCH_MULTI}/libpulse-simple.so.0"
[ -e "/usr/lib/${ARCH_MULTI}/libpulse.so.0" ] && [ ! -e "/usr/lib/${ARCH_MULTI}/libpulse.so" ] && PULSE_LIB="-L=/usr/lib/${ARCH_MULTI}/libpulse.so.0"

ldc2 -O3 -release -boundscheck=on -wi \
  -mcpu=x86-64 -mattr=-avx,-avx2,-bmi,-bmi2,-fma,-lzcnt \
  -I="$ABI_ROOT/source" \
  "$ABI_ROOT/source/mech/abi/package.d" \
  "$ABI_ROOT/source/mech/abi/shm.d" \
  "$ABI_ROOT/source/mech/abi/io_shm.d" \
  "$ABI_ROOT/source/mech/abi/intercom.d" \
  "$ABI_ROOT/source/mech/abi/motion.d" \
  "$REPO_ROOT/hub/src/mech_comd.d" \
  "$OPUS_LIB" \
  "$PULSE_SIMPLE_LIB" \
  "$PULSE_LIB" \
  -L=-lpthread \
  -L=-lm \
  -of="$WORK_DIR/mech-comd"

strip --strip-unneeded "$WORK_DIR/mech-comd"

verify_atom_isa() {
  local bin_path="$1"
  local dis_file="$WORK_DIR/disasm.txt"
  local isa_regex='%ymm|%zmm|\b(vmov[a-z0-9]*|vpxor[a-z0-9]*|vxorps|vxorpd|vpadd[a-z0-9]*|vpsub[a-z0-9]*|vpcmpeq[a-z0-9]*|vzeroupper|vzeroall|vfmadd[a-z0-9]*|vfmsub[a-z0-9]*|vfnmadd[a-z0-9]*|vfnmsub[a-z0-9]*|andn|bextr|blsi|blsmsk|blsr|shlx|shrx|sarx|mulx|rorx|bzhi|pdep|pext|lzcnt)\b'
  objdump -d "$bin_path" > "$dis_file"
  local hits
  hits="$(grep -Ec "$isa_regex" "$dis_file" || true)"
  if [ "$hits" -ne 0 ]; then
    echo "[FAIL] Non-portable AVX/AVX2/BMI1/BMI2/FMA/LZCNT instructions ($hits hits) leaked into $bin_path!" >&2
    grep -E "$isa_regex" "$dis_file" | head -n 15 >&2
    exit 1
  fi
  echo "[PASS] Atom-ISA gate verified: 0 AVX/AVX2/BMI1/BMI2/FMA/LZCNT instructions in $(basename "$bin_path")."
}

verify_atom_isa "$WORK_DIR/mech-comd"

if [ -f "$REPO_ROOT/vendor/rnnoise/.libs/librnnoise.a" ]; then
  echo "[1b/5] Running 48 kHz 3-stage VoicePipe DSP SNR/latency gate (Goldmont ISA + boundscheck=on)..."
  ldc2 -O3 -release -boundscheck=on -wi \
    -mcpu=x86-64 -mattr=-avx,-avx2,-bmi,-bmi2,-fma,-lzcnt \
    "$REPO_ROOT/hub/src/voice_pipe.d" \
    "$REPO_ROOT/hub/src/test_voice_pipe.d" \
    "$REPO_ROOT/vendor/rnnoise/.libs/librnnoise.a" \
    -L=-lm \
    -of="$WORK_DIR/test_voice_pipe"
  verify_atom_isa "$WORK_DIR/test_voice_pipe"
  "$WORK_DIR/test_voice_pipe"
  rm -f /tmp/aparoid_synth_noisy_48k.wav /tmp/aparoid_synth_clean_48k.wav
fi

echo "[2/5] Compiling sanitized SQLite Cartridge Blueprint from cartridges/aparoid_com_hub.sql..."
BLUEPRINT_SQLITE="$WORK_DIR/aparoid-com-hub.sqlite"
python3 - "$REPO_ROOT/cartridges/aparoid_com_hub.sql" "$BLUEPRINT_SQLITE" << 'PYEOF'
import pathlib, sqlite3, sys
sql_text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
db_path = sys.argv[2]
conn = sqlite3.connect(db_path)
conn.executescript(sql_text)
conn.execute("PRAGMA journal_mode=DELETE;")
conn.execute("VACUUM;")
cnt = conn.execute("SELECT COUNT(*) FROM sys_globals WHERE family='COM';").fetchone()[0]
conn.close()
assert cnt >= 11, f"Blueprint missing COM.* globals (found {cnt})"
PYEOF

echo "[3/5] Staging FHS v1.2 tree for ${DEB_FILENAME}..."
install -d -m 0755 \
  "$STAGE_ROOT/DEBIAN" \
  "$STAGE_ROOT/usr/lib/mech/mech-com" \
  "$STAGE_ROOT/usr/bin" \
  "$STAGE_ROOT/etc/mech/packages.d" \
  "$STAGE_ROOT/usr/share/mech/cartridges" \
  "$STAGE_ROOT/lib/systemd/system" \
  "$STAGE_ROOT/usr/share/doc/mech-com"

install -m 0755 "$WORK_DIR/mech-comd" "$STAGE_ROOT/usr/lib/mech/mech-com/mech-comd"
install -m 0755 "$REPO_ROOT/scripts/stamp-aparoid-cartridge" "$STAGE_ROOT/usr/lib/mech/mech-com/stamp-aparoid-cartridge"
ln -s ../lib/mech/mech-com/mech-comd "$STAGE_ROOT/usr/bin/mech-comd"
ln -s ../lib/mech/mech-com/mech-comd "$STAGE_ROOT/usr/bin/mech-voice"
ln -s ../lib/mech/mech-com/mech-comd "$STAGE_ROOT/usr/bin/aparoid-udp-hub"

install -m 0644 "$REPO_ROOT/packaging/com.conf" "$STAGE_ROOT/etc/mech/com.conf"
sed "s/\"version\": \"[^\"]*\"/\"version\": \"${VERSION}\"/" \
  "$REPO_ROOT/packaging/mech-com.json" > "$STAGE_ROOT/etc/mech/packages.d/mech-com.json"
chmod 0644 "$STAGE_ROOT/etc/mech/packages.d/mech-com.json"

install -m 0644 "$BLUEPRINT_SQLITE" "$STAGE_ROOT/usr/share/mech/cartridges/aparoid-com-hub.sqlite"
install -m 0644 "$REPO_ROOT/systemd/mech-com.service" "$STAGE_ROOT/lib/systemd/system/mech-com.service"
install -m 0644 "$REPO_ROOT/README.md" "$STAGE_ROOT/usr/share/doc/mech-com/README.md"
install -m 0644 "$REPO_ROOT/docs/SHM_COM_CONTRACT.md" "$STAGE_ROOT/usr/share/doc/mech-com/SHM_COM_CONTRACT.md"

sed -e "s/@VERSION@/${VERSION}/g" -e "s/@ARCH@/${ARCH}/g" \
  "$REPO_ROOT/packaging/DEBIAN/control.in" > "$STAGE_ROOT/DEBIAN/control"
chmod 0644 "$STAGE_ROOT/DEBIAN/control"
install -m 0644 "$REPO_ROOT/packaging/DEBIAN/conffiles" "$STAGE_ROOT/DEBIAN/conffiles"
install -m 0755 "$REPO_ROOT/packaging/DEBIAN/postinst" "$STAGE_ROOT/DEBIAN/postinst"
install -m 0755 "$REPO_ROOT/packaging/DEBIAN/prerm" "$STAGE_ROOT/DEBIAN/prerm"
install -m 0755 "$REPO_ROOT/packaging/DEBIAN/postrm" "$STAGE_ROOT/DEBIAN/postrm"

BUILT_DEB="$WORK_DIR/$DEB_FILENAME"
dpkg-deb --build --root-owner-group "$STAGE_ROOT" "$BUILT_DEB" >/dev/null

echo "[4/5] Running deterministic v1.2 Packaging Law smoke-test gate..."
mkdir -p "$VERIFY_DIR/rootfs" "$VERIFY_DIR/control"
dpkg-deb -x "$BUILT_DEB" "$VERIFY_DIR/rootfs"
dpkg-deb -e "$BUILT_DEB" "$VERIFY_DIR/control"

CONTENTS="$(dpkg-deb --contents "$BUILT_DEB")"
echo "$CONTENTS"

for req_path in \
  "./usr/lib/mech/mech-com/mech-comd" \
  "./usr/lib/mech/mech-com/stamp-aparoid-cartridge" \
  "./usr/bin/mech-comd" \
  "./etc/mech/com.conf" \
  "./etc/mech/packages.d/mech-com.json" \
  "./usr/share/mech/cartridges/aparoid-com-hub.sqlite" \
  "./lib/systemd/system/mech-com.service"
do
  echo "$CONTENTS" | grep -Fq "$req_path" || { echo "[FAIL] Missing required path in .deb: $req_path" >&2; exit 1; }
done

if echo "$CONTENTS" | grep -Eq '\.(env|pyc)|__pycache__|/opt/|-wal|-shm'; then
  echo "[FAIL] Forbidden runtime/legacy path leaked into .deb!" >&2
  exit 1
fi

while IFS= read -r cf; do
  [ -z "$cf" ] && continue
  case "$cf" in /etc/mech/*) ;; *) echo "[FAIL] Conffile outside /etc/mech/: $cf" >&2; exit 1 ;; esac
  [ -f "$VERIFY_DIR/rootfs${cf}" ] || { echo "[FAIL] Conffile missing from payload: $cf" >&2; exit 1; }
done < "$VERIFY_DIR/control/conffiles"

for maint in postinst prerm postrm; do
  sh -n "$VERIFY_DIR/control/$maint"
done

UNIT_FILE="$VERIFY_DIR/rootfs/lib/systemd/system/mech-com.service"
grep -Fq "User=mech" "$UNIT_FILE" || { echo "[FAIL] Unit missing User=mech" >&2; exit 1; }
grep -Fq "Group=mech" "$UNIT_FILE" || { echo "[FAIL] Unit missing Group=mech" >&2; exit 1; }
grep -Fq "Restart=on-failure" "$UNIT_FILE" || { echo "[FAIL] Unit missing Restart=on-failure" >&2; exit 1; }
grep -Fq "After=network-online.target mech-studio.service" "$UNIT_FILE" || { echo "[FAIL] Unit missing After= mech-studio.service" >&2; exit 1; }
grep -Fq "Wants=network-online.target mech-studio.service" "$UNIT_FILE" || { echo "[FAIL] Unit missing Wants= mech-studio.service" >&2; exit 1; }

# Run unpacked mech-comd --selftest
"$VERIFY_DIR/rootfs/usr/lib/mech/mech-com/mech-comd" --selftest

# Smoke-test idempotent stamp-aparoid-cartridge (initial stamp + no-overwrite guard + --force)
STAMP_TARGET="$WORK_DIR/test_studio_stamp.sqlite"
MECH_CARTRIDGE_BLUEPRINT="$VERIFY_DIR/rootfs/usr/share/mech/cartridges/aparoid-com-hub.sqlite" \
  "$VERIFY_DIR/rootfs/usr/lib/mech/mech-com/stamp-aparoid-cartridge" "$STAMP_TARGET"
echo "-- sentinel" >/dev/null
MECH_CARTRIDGE_BLUEPRINT="$VERIFY_DIR/rootfs/usr/share/mech/cartridges/aparoid-com-hub.sqlite" \
  "$VERIFY_DIR/rootfs/usr/lib/mech/mech-com/stamp-aparoid-cartridge" "$STAMP_TARGET" | grep -Fq "[SKIP]"

echo "[5/5] Smoke gate PASSED. Writing artifact to dist/${DEB_FILENAME}..."
mkdir -p "$REPO_ROOT/dist"
cp -f "$BUILT_DEB" "$REPO_ROOT/dist/$DEB_FILENAME"
echo "[PASS] Built & verified: $REPO_ROOT/dist/$DEB_FILENAME ($(stat -c '%s' "$REPO_ROOT/dist/$DEB_FILENAME") bytes)"
