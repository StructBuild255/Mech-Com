-- ============================================================================
-- Aparoid Comms Hub Cartridge Blueprint (Sanitized v1.2 SQLite Seed)
-- Target: /usr/share/mech/cartridges/aparoid-com-hub.sqlite
-- Contains ZERO site secrets, API tokens, WireGuard keys, or LAN passwords.
-- ============================================================================

BEGIN TRANSACTION;

CREATE TABLE IF NOT EXISTS sys_families (
    name TEXT PRIMARY KEY,
    description TEXT
);

CREATE TABLE IF NOT EXISTS sys_globals (
    name TEXT NOT NULL,
    var_type TEXT,
    value_str TEXT,
    persistent INTEGER DEFAULT 1,
    description TEXT,
    updated_at TEXT,
    initial_value TEXT DEFAULT '',
    stale_timeout_ms INTEGER DEFAULT 0,
    family TEXT NOT NULL DEFAULT 'GENERAL',
    access_scope TEXT DEFAULT 'private',
    PRIMARY KEY (family, name)
);

CREATE TABLE IF NOT EXISTS plc_tasks (
    task_name TEXT PRIMARY KEY,
    interval_ms REAL,
    display_unit TEXT DEFAULT 'sec',
    schedule_at TEXT DEFAULT '06:00 AM',
    priority INTEGER,
    enabled INTEGER DEFAULT 1,
    description TEXT,
    last_cycle_ms REAL DEFAULT 0.0,
    cycle_count INTEGER DEFAULT 0,
    last_run TEXT DEFAULT 'NEVER',
    max_consec_faults INTEGER DEFAULT 3,
    consec_faults INTEGER DEFAULT 0,
    on_fault_block TEXT DEFAULT 'NONE',
    overrun_count INTEGER DEFAULT 0,
    status TEXT DEFAULT 'READY',
    cpu_core INTEGER DEFAULT -1,
    owned_families TEXT DEFAULT ''
);

CREATE TABLE IF NOT EXISTS logic_blocks (
    name TEXT PRIMARY KEY,
    block_type TEXT DEFAULT 'DLANG',
    family TEXT DEFAULT 'GENERAL',
    category TEXT DEFAULT 'GENERAL',
    parent_block TEXT DEFAULT '',
    params_spec TEXT DEFAULT '',
    task_name TEXT DEFAULT 'NONE',
    task_order INTEGER DEFAULT 10,
    trigger_mode TEXT DEFAULT 'NONE',
    enabled INTEGER DEFAULT 1,
    description TEXT,
    code TEXT,
    current_rev INTEGER DEFAULT 1,
    last_author TEXT DEFAULT 'blueprint',
    last_run TEXT,
    last_status TEXT,
    last_output TEXT,
    last_duration_ms REAL DEFAULT 0.0,
    run_count INTEGER DEFAULT 0,
    params_json TEXT DEFAULT '[]',
    compiled_blob BLOB,
    abi_tag TEXT DEFAULT '',
    params TEXT DEFAULT '',
    compiled_sig TEXT DEFAULT '',
    block_id TEXT DEFAULT '',
    allow_remote_rpc INTEGER DEFAULT 0,
    faulted INTEGER DEFAULT 0,
    last_error TEXT DEFAULT ''
);

CREATE TABLE IF NOT EXISTS sys_kv (
    key TEXT PRIMARY KEY,
    val TEXT
);

CREATE TABLE IF NOT EXISTS nic_roles (
    ifname TEXT PRIMARY KEY,
    role TEXT NOT NULL DEFAULT 'UNASSIGNED',
    ipv4_cidr TEXT NOT NULL DEFAULT '',
    updated_at TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS aparoid_hub_metadata (
    hub_profile_id TEXT PRIMARY KEY,
    title TEXT NOT NULL,
    udp_port INTEGER NOT NULL DEFAULT 51999,
    hotspot_ipv4 TEXT NOT NULL DEFAULT '10.78.0.1',
    channel_groups INTEGER NOT NULL DEFAULT 4,
    lease_timeout_ms INTEGER NOT NULL DEFAULT 1000,
    peer_timeout_ms INTEGER NOT NULL DEFAULT 3000,
    blueprint_version TEXT NOT NULL DEFAULT '0.3.0'
);

CREATE TABLE IF NOT EXISTS aparoid_beltpack_slots (
    slot_id INTEGER PRIMARY KEY,
    logical_name TEXT NOT NULL UNIQUE,
    default_channel INTEGER NOT NULL DEFAULT 1,
    online_tag TEXT NOT NULL,
    mic_muted_tag TEXT NOT NULL,
    rx_muted_tag TEXT NOT NULL,
    notes TEXT DEFAULT ''
);

CREATE TABLE IF NOT EXISTS aparoid_channel_matrix (
    channel_id INTEGER PRIMARY KEY,
    label TEXT NOT NULL,
    role_desc TEXT NOT NULL
);

CREATE VIEW IF NOT EXISTS global_variables AS SELECT * FROM sys_globals;
CREATE VIEW IF NOT EXISTS sys_tasks AS SELECT * FROM plc_tasks;
CREATE VIEW IF NOT EXISTS blocks AS SELECT * FROM logic_blocks;

-- Seed Family & Hub Metadata
INSERT OR REPLACE INTO sys_families (name, description) VALUES
    ('GENERAL', 'Default controller global namespace'),
    ('COM',     'Mech-Com 48 kHz Opus Mix-Minus Hub & Beltpack Sidecar Namespace');

INSERT OR REPLACE INTO sys_kv (key, val) VALUES
    ('cartridge_blueprint_id',      'aparoid-com-hub'),
    ('cartridge_blueprint_version', '0.3.0'),
    ('legacy_demo_scrubbed_v1',     '1');

INSERT OR REPLACE INTO aparoid_hub_metadata
    (hub_profile_id, title, udp_port, hotspot_ipv4, channel_groups, lease_timeout_ms, peer_timeout_ms, blueprint_version)
VALUES
    ('aparoid-default', 'Aparoid Crew Mix-Minus Hub', 51999, '10.78.0.1', 4, 1000, 3000, '0.3.0');

INSERT OR REPLACE INTO aparoid_beltpack_slots
    (slot_id, logical_name, default_channel, online_tag, mic_muted_tag, rx_muted_tag, notes)
VALUES
    (1, 'mech-mobile-01', 1, 'COM.beltpack_1_online', 'COM.beltpack_1_mic_muted', 'COM.beltpack_1_rx_muted', 'Primary Droidian Beltpack Spoke #1'),
    (2, 'mech-mobile-02', 1, 'COM.beltpack_2_online', 'COM.beltpack_2_mic_muted', 'COM.beltpack_2_rx_muted', 'Secondary Droidian Beltpack Spoke #2');

INSERT OR REPLACE INTO aparoid_channel_matrix (channel_id, label, role_desc) VALUES
    (1, 'CH 01', 'Primary Crew Operations'),
    (2, 'CH 02', 'Maintenance & Rigging'),
    (3, 'CH 03', 'Safety & Spotter'),
    (4, 'CH 04', 'Auxiliary / Bench Test');

-- Seed Canonical COM.* Sidecar GVL Tags (Mech-ABI v0.3.0 Contract)
INSERT OR REPLACE INTO sys_globals
    (family, name, var_type, value_str, initial_value, persistent, stale_timeout_ms, access_scope, description, updated_at)
VALUES
    ('COM', 'heartbeat',            'int',   '0',     '0',     0, 1000, 'read_only', '10 Hz monotonic dead-man lease counter from mech-comd', '2026-11-17T00:00:00Z'),
    ('COM', 'online_headsets',      'int',   '0',     '0',     0, 1000, 'read_only', 'Total active beltpack spokes connected to UDP :51999',  '2026-11-17T00:00:00Z'),
    ('COM', 'beltpack_1_online',    'bool',  'false', 'false', 0, 3000, 'read_only', 'True while mech-mobile-01 spoke lease is active',      '2026-11-17T00:00:00Z'),
    ('COM', 'beltpack_2_online',    'bool',  'false', 'false', 0, 3000, 'read_only', 'True while mech-mobile-02 spoke lease is active',      '2026-11-17T00:00:00Z'),
    ('COM', 'beltpack_1_mic_muted', 'bool',  'false', 'false', 0, 3000, 'read_only', 'True when mech-mobile-01 asserts FLAG_MUTED',           '2026-11-17T00:00:00Z'),
    ('COM', 'beltpack_2_mic_muted', 'bool',  'false', 'false', 0, 3000, 'read_only', 'True when mech-mobile-02 asserts FLAG_MUTED',           '2026-11-17T00:00:00Z'),
    ('COM', 'beltpack_1_rx_muted',  'bool',  'false', 'false', 0, 3000, 'read_only', 'True when mech-mobile-01 asserts FLAG_RX_MUTED',        '2026-11-17T00:00:00Z'),
    ('COM', 'beltpack_2_rx_muted',  'bool',  'false', 'false', 0, 3000, 'read_only', 'True when mech-mobile-02 asserts FLAG_RX_MUTED',        '2026-11-17T00:00:00Z'),
    ('COM', 'ptt_active',           'bool',  'false', 'false', 0, 1000, 'read_only', 'True when any beltpack asserts FLAG_PTT_BOB',           '2026-11-17T00:00:00Z'),
    ('COM', 'last_transcript',      'str',   '',      '',      0, 0,    'read_only', 'Latest advisory UTF-8 operator transcript',             '2026-11-17T00:00:00Z'),
    ('COM', 'candidate_value',      'float', '0.0',   '0.0',   0, 0,    'read_only', 'Advisory numeric setpoint candidate (PLC gated)',       '2026-11-17T00:00:00Z'),
    ('COM', 'ch0_online',           'bool',  'false', 'false', 0, 3000, 'read_only', 'CH 01 talk-group active indicator',                     '2026-11-17T00:00:00Z'),
    ('COM', 'ch0_mic_rms',          'float', '0.0',   '0.0',   0, 3000, 'read_only', 'CH 01 combined speech level (0..100%)',                 '2026-11-17T00:00:00Z'),
    ('COM', 'ch0_muted',            'bool',  'false', 'false', 0, 3000, 'read_only', 'CH 01 all-units-muted indicator',                       '2026-11-17T00:00:00Z'),
    ('COM', 'ch0_headset',          'str',   'CH 01 (Standby)', 'CH 01 (Standby)', 0, 3000, 'read_only', 'CH 01 roster summary',            '2026-11-17T00:00:00Z'),
    ('COM', 'ch1_online',           'bool',  'false', 'false', 0, 3000, 'read_only', 'CH 02 talk-group active indicator',                     '2026-11-17T00:00:00Z'),
    ('COM', 'ch1_mic_rms',          'float', '0.0',   '0.0',   0, 3000, 'read_only', 'CH 02 combined speech level (0..100%)',                 '2026-11-17T00:00:00Z'),
    ('COM', 'ch1_muted',            'bool',  'false', 'false', 0, 3000, 'read_only', 'CH 02 all-units-muted indicator',                       '2026-11-17T00:00:00Z'),
    ('COM', 'ch1_headset',          'str',   'CH 02 (Standby)', 'CH 02 (Standby)', 0, 3000, 'read_only', 'CH 02 roster summary',            '2026-11-17T00:00:00Z'),
    ('COM', 'ch2_online',           'bool',  'false', 'false', 0, 3000, 'read_only', 'CH 03 talk-group active indicator',                     '2026-11-17T00:00:00Z'),
    ('COM', 'ch2_mic_rms',          'float', '0.0',   '0.0',   0, 3000, 'read_only', 'CH 03 combined speech level (0..100%)',                 '2026-11-17T00:00:00Z'),
    ('COM', 'ch2_muted',            'bool',  'false', 'false', 0, 3000, 'read_only', 'CH 03 all-units-muted indicator',                       '2026-11-17T00:00:00Z'),
    ('COM', 'ch2_headset',          'str',   'CH 03 (Standby)', 'CH 03 (Standby)', 0, 3000, 'read_only', 'CH 03 roster summary',            '2026-11-17T00:00:00Z'),
    ('COM', 'ch3_online',           'bool',  'false', 'false', 0, 3000, 'read_only', 'CH 04 talk-group active indicator',                     '2026-11-17T00:00:00Z'),
    ('COM', 'ch3_mic_rms',          'float', '0.0',   '0.0',   0, 3000, 'read_only', 'CH 04 combined speech level (0..100%)',                 '2026-11-17T00:00:00Z'),
    ('COM', 'ch3_muted',            'bool',  'false', 'false', 0, 3000, 'read_only', 'CH 04 all-units-muted indicator',                       '2026-11-17T00:00:00Z'),
    ('COM', 'ch3_headset',          'str',   'CH 04 (Standby)', 'CH 04 (Standby)', 0, 3000, 'read_only', 'CH 04 roster summary',            '2026-11-17T00:00:00Z');

COMMIT;
