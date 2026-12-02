# Mech-Com (`v0.3.1`)

Real-time `@nogc nothrow` 48 kHz Opus VoIP UDP `:51999` Mix-Minus Hub & **Mech-Studio** `/dev/shm/mech_gvl` v3 Comms Sidecar (`mech-comd`), linked against **Mech-ABI** (`v0.5.0`).

## v1.2 FHS Packaging Layout (`PACKAGING_LAW_v1.2.md`)
- `/usr/lib/mech/mech-com/mech-comd` (`/usr/bin/mech-comd`) — Real-time mix-minus hub & SHM sidecar daemon
- `/usr/lib/mech/mech-com/stamp-aparoid-cartridge` — Idempotent cartridge initializer (`--force` required to overwrite existing DB)
- `/etc/mech/com.conf` — Debian `conffile` (bind IP, UDP port `51999`, `/dev/shm/mech_gvl`, channel matrix, lease timing)
- `/etc/mech/packages.d/mech-com.json` — Package capability & `COM.*` tag-ownership manifest
- `/usr/share/mech/cartridges/aparoid-com-hub.sqlite` — Sanitized Aparoid Comms Hub SQLite blueprint (compiled from tracked `cartridges/aparoid_com_hub.sql`)
- `/lib/systemd/system/mech-com.service` — Systemd unit (`Restart=on-failure`, ordered after `mech-studio.service`)

## Build & Verify `.deb` Package
```bash
./scripts/build_deb.sh
# Outputs verified artifact to dist/mech-com_0.3.1_amd64.deb
```
