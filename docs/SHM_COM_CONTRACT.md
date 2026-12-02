# Mech-Studio `/dev/shm/mech_gvl` Comms Sidecar Contract (`SHM_COM_CONTRACT.md`)

## 1. Purpose & Strict Sidecar Boundary

`Mech-Com` (`mech-comd`) integrates with **`Mech-Studio`** strictly as an **out-of-process POSIX shared-memory sidecar** governed by **`Mech-ABI` (`v0.5.0`)**:
- **Zero Core PLC Coupling:** `Mech-Com` imports `mech.abi` (`mech.abi.shm` & `mech.abi.intercom`) and never mutates foreign PLC namespaces or bypasses `slot.forced` / seqlock v3 invariants.
- **Strict Hub-and-Spoke Topology:** `mech-comd` acts as the authoritative central hub (`node_id = 0`, `hub_flags` bit0 = `1` on UDP `:51999`, configured via `/etc/mech/com.conf`). Beltpack spokes (`mech-mobile-01`, `mech-mobile-02`) bind ephemeral client ports and lock exclusively onto `node_id == 0`.
- **Dead-Man Heartbeat Lease:** `mech-comd` increments `COM.heartbeat` every `100 ms` (`10 Hz`). PLC logic treats `COM.*` tags as stale/offline if `COM.heartbeat` stops advancing for `> 1,000 ms` (`lease_timeout_ms`).

---

## 2. Exact v3 Binary Memory Layout (`/dev/shm/mech_gvl` — `1,637,632` Bytes)

Little-endian (`x86_64` / `aarch64`), natural 8-byte alignment (`MechShmLayout` in `mech.abi.shm`):

| Region | Offset | Size (Bytes) | Description |
| :--- | ---: | ---: | :--- |
| `ShmHeader` | `0` | `1,024` | `magic = 0x4D454348` (`"MECH"`), `version_ = 3`, `num_globals` (`<= 4096`), `schema_gen`, `engine_heartbeat_ns`, `sim_mode`, `interlock_trip_count`, physical I/O mirror |
| `ShmVarSlot[4096]` | `1,024` | `1,474,560` (`4096 * 360`) | Family-qualified GVL tag table (`360` bytes per slot, `name[48]` + `family[32]`, `aux_u32` at offset `92`) |
| `ShmTaskSlot[64]` | `1,475,584` | `10,240` (`64 * 160`) | Task scheduler & RT jitter telemetry |
| `ShmFsmSpotlight[16]` | `1,485,824` | `4,096` (`16 * 256`) | Live plain-English FSM & interlock spotlight banners |
| `ShmFlightRing` | `1,489,920` | `16,448` | `256 x 64 B` lock-free black-box transition/fault ring |
| `ShmMechScope` | `1,506,368` | `131,264` | 8-channel 1 kHz oscilloscope capture ring |

---

## 3. Canonical `COM.*` Tag Contract

| GVL Tag (`FAMILY.name`) | `var_type` | Semantics |
| :--- | :--- | :--- |
| `COM.beltpack_1_online` | `BOOL` (`2`) | `true` while provisioned Beltpack #1 (`beltpack_1_id`, default `mech-mobile-01`) lease is active (`<= peer_timeout_ms`). |
| `COM.beltpack_2_online` | `BOOL` (`2`) | `true` while provisioned Beltpack #2 (`beltpack_2_id`, default `mech-mobile-02`) lease is active (`<= peer_timeout_ms`). |
| `COM.beltpack_1_mic_muted` | `BOOL` (`2`) | `true` when Beltpack #1 asserts `FLAG_MUTED` (`0x01`). |
| `COM.beltpack_2_mic_muted` | `BOOL` (`2`) | `true` when Beltpack #2 asserts `FLAG_MUTED` (`0x01`). |
| `COM.beltpack_1_rx_muted` | `BOOL` (`2`) | `true` when Beltpack #1 asserts `FLAG_RX_MUTED` (`0x08`, earcup mute). |
| `COM.beltpack_2_rx_muted` | `BOOL` (`2`) | `true` when Beltpack #2 asserts `FLAG_RX_MUTED` (`0x08`, earcup mute). |
| `COM.ptt_active` | `BOOL` (`2`) | `true` whenever any online beltpack asserts `FLAG_PTT_BOB` (`0x04`). |
| `COM.last_transcript` | `STR` (`3`) | Latest UTF-8 utterance delivered via `PKT_TEXT_UTF8` or `PKT_CANDIDATE_RPC`. |
| `COM.candidate_value` | `FLOAT` (`0`) | Advisory numeric candidate extracted from transcript/RPC (PLC confirmation gated). |
| `COM.heartbeat` | `INT` (`1`) | `10 Hz` monotonic dead-man lease counter (`1,000 ms` stale window). |
| `COM.online_headsets` | `INT` (`1`) | Total active beltpacks across `CH 01..CH 04`. |
