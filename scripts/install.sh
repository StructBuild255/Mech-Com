#!/usr/bin/env bash
set -euo pipefail

# Direct v1.2 FHS manual installer fallback (prefer `apt-get install mech-com`)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

"$REPO_ROOT/scripts/build_deb.sh"
echo "[OK] Built dist/mech-com_0.3.1_amd64.deb — install via: sudo dpkg -i dist/mech-com_0.3.1_amd64.deb"
