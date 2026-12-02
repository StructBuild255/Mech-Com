module mech_comd;

import core.atomic : atomicLoad, atomicStore, MemoryOrder;
import core.stdc.errno : errno, EAGAIN, EWOULDBLOCK, EINTR;
import core.stdc.math : sqrtf, tanhf, fabsf, sinf, cosf, log10f;
import core.stdc.stdio : printf, fprintf, stderr, snprintf, fflush, stdout, fopen, fclose, fgets, fwrite, FILE;
import core.stdc.stdlib : atoi, calloc, free;
import core.stdc.string : memset, memcpy, strlen, strncmp, strcmp;
import core.sys.posix.fcntl : open, fcntl, O_RDWR, F_GETFL, F_SETFL, O_NONBLOCK;
import core.sys.posix.netinet.in_ : sockaddr_in, INADDR_ANY, htons, htonl, ntohl, ntohs, IPPROTO_IP, IPPROTO_TCP;
import core.sys.posix.netinet.tcp : TCP_NODELAY;
import core.sys.posix.signal : signal, SIGINT, SIGTERM, SIGPIPE, SIG_IGN;
import core.sys.posix.sys.mman : mmap, munmap, PROT_READ, PROT_WRITE, MAP_SHARED, MAP_FAILED;
import core.sys.posix.sys.socket : socket, bind, recvfrom, sendto, setsockopt, connect, send, recv,
    sockaddr, socklen_t, AF_INET, SOCK_DGRAM, SOCK_STREAM, SOL_SOCKET, SO_REUSEADDR, SO_BROADCAST, SO_RCVBUF, SO_SNDBUF,
    SO_RCVTIMEO, SO_SNDTIMEO;
import core.sys.posix.sys.stat : stat, fstat, stat_t, ino_t;
import core.sys.posix.sys.time : timeval;
import core.sys.posix.time : clock_gettime, timespec, CLOCK_MONOTONIC;
import core.sys.posix.unistd : close, usleep, unlink, ftruncate;
import core.thread : Thread;

import mech.abi;

enum string MECH_COM_VERSION      = "0.3.3";
enum string DEFAULT_COM_CONF_PATH = "/etc/mech/com.conf";

extern (C) int clock_nanosleep(int clock_id, int flags, const(timespec)* request, timespec* remain) @nogc nothrow;
enum int TIMER_ABSTIME = 1;

extern (C) @nogc nothrow {
    struct pollfd {
        int   fd;
        short events;
        short revents;
    }
    enum short POLLIN = 0x0001;
    int poll(pollfd* fds, ulong nfds, int timeout);
}

// ============================================================================
// Externalized Hub Configuration (/etc/mech/com.conf)
// ============================================================================
struct ComHubConfig {
    uint       bindIpHostOrder     = INADDR_ANY; // 0.0.0.0 default (supports 10.78.0.1 etc.)
    char[64]   bindAddrStr         = 0;
    char[64]   hubIpStr            = 0;
    ushort     udpPort             = INTERCOM_UDP_PORT;
    char[128]  shmPath             = 0;
    ubyte      channelGroups       = INTERCOM_CHANNEL_GROUPS;
    char[32][INTERCOM_CHANNEL_GROUPS] channelNames;
    uint       heartbeatIntervalMs = COM_DEFAULT_HEARTBEAT_INTERVAL_MS;
    uint       leaseTimeoutMs      = COM_DEFAULT_LEASE_TIMEOUT_MS;
    uint       peerTimeoutMs       = COM_DEFAULT_PEER_TIMEOUT_MS;
    ubyte      beltpack1Id         = 1;
    ubyte      beltpack2Id         = 2;
    bool       localMonitor        = false;
    bool       valkeyEnabled       = false;
    uint       valkeyIpHostOrder   = 0x7F000001u; // 127.0.0.1
    ushort     valkeyPort          = 6379;
    bool       bobEnabled          = false;       // Optional external BOB plugin socket tap (disabled by default)
    uint       bobIpHostOrder      = 0;
    ushort     bobPort             = 0;
    char[64]   bobEndpointStr      = 0;

    void initDefaults() @nogc nothrow {
        bindIpHostOrder     = INADDR_ANY;
        udpPort             = INTERCOM_UDP_PORT;
        channelGroups       = INTERCOM_CHANNEL_GROUPS;
        heartbeatIntervalMs = COM_DEFAULT_HEARTBEAT_INTERVAL_MS;
        leaseTimeoutMs      = COM_DEFAULT_LEASE_TIMEOUT_MS;
        peerTimeoutMs       = COM_DEFAULT_PEER_TIMEOUT_MS;
        beltpack1Id         = 1;
        beltpack2Id         = 2;
        localMonitor        = false;
        valkeyEnabled       = false;
        valkeyIpHostOrder   = 0x7F000001u;
        valkeyPort          = 6379;
        bobEnabled          = false;
        bobIpHostOrder      = 0;
        bobPort             = 0;

        shmCopyFixedStr(bindAddrStr,    "0.0.0.0");
        shmCopyFixedStr(hubIpStr,       DEFAULT_HUB_IPV4_STR);
        shmCopyFixedStr(shmPath,        DEFAULT_MECH_GVL_PATH);
        shmCopyFixedStr(bobEndpointStr, "disabled");
        shmCopyFixedStr(channelNames[0], "CH 01");
        shmCopyFixedStr(channelNames[1], "CH 02");
        shmCopyFixedStr(channelNames[2], "CH 03");
        shmCopyFixedStr(channelNames[3], "CH 04");
    }
}

__gshared ComHubConfig g_cfg;

private bool parseIpv4HostOrder(const(char)[] s, out uint hostOrderIp) nothrow @nogc pure {
    hostOrderIp = 0;
    if (s.length == 0) return false;
    uint[4] octets = 0;
    size_t part = 0;
    bool hasDigit = false;
    for (size_t i = 0; i < s.length; ++i) {
        char c = s[i];
        if (c >= '0' && c <= '9') {
            octets[part] = octets[part] * 10 + cast(uint)(c - '0');
            if (octets[part] > 255) return false;
            hasDigit = true;
        } else if (c == '.') {
            if (!hasDigit || part >= 3) return false;
            part++;
            hasDigit = false;
        } else {
            return false;
        }
    }
    if (!hasDigit || part != 3) return false;
    hostOrderIp = (octets[0] << 24) | (octets[1] << 16) | (octets[2] << 8) | octets[3];
    return true;
}

private int parseSmallInt(const(char)[] v) nothrow @nogc {
    char[24] tmp = 0;
    size_t cl = v.length < 23 ? v.length : 23;
    if (cl > 0) memcpy(tmp.ptr, v.ptr, cl);
    return atoi(tmp.ptr);
}

private bool parseEndpointIpPort(const(char)[] raw, out uint ipOut, out ushort portOut, ushort defaultPort = 52099) nothrow @nogc pure {
    ipOut = 0;
    portOut = defaultPort;
    if (raw.length == 0) return false;
    ptrdiff_t colon = -1;
    for (size_t i = 0; i < raw.length; ++i) {
        if (raw[i] == ':') { colon = cast(ptrdiff_t)i; break; }
    }
    const(char)[] hostPart = (colon > 0) ? raw[0 .. cast(size_t)colon] : raw;
    if (!parseIpv4HostOrder(hostPart, ipOut) || ipOut == 0) return false;
    if (colon > 0 && cast(size_t)(colon + 1) < raw.length) {
        uint p = 0;
        for (size_t j = cast(size_t)(colon + 1); j < raw.length; ++j) {
            char c = raw[j];
            if (c < '0' || c > '9') return false;
            p = p * 10u + cast(uint)(c - '0');
            if (p > 65535u) return false;
        }
        if (p == 0) return false;
        portOut = cast(ushort)p;
    }
    return true;
}

bool loadComConfigFile(const(char)* confPath, ref ComHubConfig cfg) nothrow @nogc {
    if (confPath is null || confPath[0] == 0) return false;
    FILE* fp = fopen(confPath, "r");
    if (fp is null) return false;
    scope (exit) fclose(fp);

    char[256] lineBuf = 0;
    while (fgets(lineBuf.ptr, cast(int)lineBuf.length, fp) !is null) {
        size_t len = strlen(lineBuf.ptr);
        while (len > 0 && (lineBuf[len - 1] == '\n' || lineBuf[len - 1] == '\r' || lineBuf[len - 1] == ' ' || lineBuf[len - 1] == '\t')) len--;
        size_t start = 0;
        while (start < len && (lineBuf[start] == ' ' || lineBuf[start] == '\t')) start++;
        if (start >= len || lineBuf[start] == '#') continue;

        const(char)[] ln = lineBuf[start .. len];
        ptrdiff_t eq = -1;
        for (size_t i = 0; i < ln.length; ++i) {
            if (ln[i] == '=') { eq = cast(ptrdiff_t)i; break; }
        }
        if (eq <= 0) continue;

        size_t kEnd = cast(size_t)eq;
        while (kEnd > 0 && (ln[kEnd - 1] == ' ' || ln[kEnd - 1] == '\t')) kEnd--;
        size_t vStart = cast(size_t)eq + 1;
        while (vStart < ln.length && (ln[vStart] == ' ' || ln[vStart] == '\t')) vStart++;

        const(char)[] k = ln[0 .. kEnd];
        const(char)[] v = ln[vStart .. $];
        if (v.length >= 2 && ((v[0] == '"' && v[$ - 1] == '"') || (v[0] == '\'' && v[$ - 1] == '\''))) {
            v = v[1 .. $ - 1];
        }

        if (shmAsciiEqualsCI(k, "bind_addr") || shmAsciiEqualsCI(k, "MECH_COM_BIND_ADDR")) {
            if (v == "0.0.0.0" || shmAsciiEqualsCI(v, "any")) {
                cfg.bindIpHostOrder = INADDR_ANY;
                shmCopyFixedStr(cfg.bindAddrStr, "0.0.0.0");
            } else {
                uint ip = 0;
                if (parseIpv4HostOrder(v, ip)) {
                    cfg.bindIpHostOrder = ip;
                    shmCopyFixedStr(cfg.bindAddrStr, v);
                }
            }
        } else if (shmAsciiEqualsCI(k, "hub_ip") || shmAsciiEqualsCI(k, "MECH_COM_HUB_IP")) {
            shmCopyFixedStr(cfg.hubIpStr, v);
        } else if (shmAsciiEqualsCI(k, "udp_port") || shmAsciiEqualsCI(k, "port") || shmAsciiEqualsCI(k, "MECH_COM_UDP_PORT")) {
            int p = parseSmallInt(v);
            if (p > 0 && p <= 65535) cfg.udpPort = cast(ushort)p;
        } else if (shmAsciiEqualsCI(k, "shm_path") || shmAsciiEqualsCI(k, "MECH_GVL_PATH")) {
            if (v.length > 0) shmCopyFixedStr(cfg.shmPath, v);
        } else if (shmAsciiEqualsCI(k, "channel_groups") || shmAsciiEqualsCI(k, "MECH_COM_CHANNELS")) {
            int cg = parseSmallInt(v);
            if (cg >= 1 && cg <= INTERCOM_CHANNEL_GROUPS) cfg.channelGroups = cast(ubyte)cg;
        } else if (shmAsciiEqualsCI(k, "channel_1_name")) {
            shmCopyFixedStr(cfg.channelNames[0], v);
        } else if (shmAsciiEqualsCI(k, "channel_2_name")) {
            shmCopyFixedStr(cfg.channelNames[1], v);
        } else if (shmAsciiEqualsCI(k, "channel_3_name")) {
            shmCopyFixedStr(cfg.channelNames[2], v);
        } else if (shmAsciiEqualsCI(k, "channel_4_name")) {
            shmCopyFixedStr(cfg.channelNames[3], v);
        } else if (shmAsciiEqualsCI(k, "heartbeat_interval_ms") || shmAsciiEqualsCI(k, "MECH_COM_HEARTBEAT_MS")) {
            int ms = parseSmallInt(v);
            if (ms >= 20 && ms <= 5000) cfg.heartbeatIntervalMs = cast(uint)ms;
        } else if (shmAsciiEqualsCI(k, "lease_timeout_ms") || shmAsciiEqualsCI(k, "MECH_COM_LEASE_TIMEOUT_MS")) {
            int ms = parseSmallInt(v);
            if (ms >= 100 && ms <= 30000) cfg.leaseTimeoutMs = cast(uint)ms;
        } else if (shmAsciiEqualsCI(k, "peer_timeout_ms") || shmAsciiEqualsCI(k, "MECH_COM_PEER_TIMEOUT_MS")) {
            int ms = parseSmallInt(v);
            if (ms >= 500 && ms <= 60000) cfg.peerTimeoutMs = cast(uint)ms;
        } else if (shmAsciiEqualsCI(k, "beltpack_1_id") || shmAsciiEqualsCI(k, "MECH_COM_BELTPACK_1_ID")) {
            ubyte id = parseBeltpackIdString(v);
            if (id > 0) cfg.beltpack1Id = id;
        } else if (shmAsciiEqualsCI(k, "beltpack_2_id") || shmAsciiEqualsCI(k, "MECH_COM_BELTPACK_2_ID")) {
            ubyte id = parseBeltpackIdString(v);
            if (id > 0) cfg.beltpack2Id = id;
        } else if (shmAsciiEqualsCI(k, "local_monitor") || shmAsciiEqualsCI(k, "MECH_COM_LOCAL_MONITOR")) {
            cfg.localMonitor = (v == "1" || shmAsciiEqualsCI(v, "true") || shmAsciiEqualsCI(v, "yes"));
        } else if (shmAsciiEqualsCI(k, "valkey_enabled") || shmAsciiEqualsCI(k, "MECH_COM_VALKEY_ENABLED")) {
            cfg.valkeyEnabled = (v == "1" || shmAsciiEqualsCI(v, "true") || shmAsciiEqualsCI(v, "yes"));
        } else if (shmAsciiEqualsCI(k, "valkey_host")) {
            uint ip = 0;
            if (parseIpv4HostOrder(v, ip)) cfg.valkeyIpHostOrder = ip;
        } else if (shmAsciiEqualsCI(k, "valkey_port")) {
            int p = parseSmallInt(v);
            if (p > 0 && p <= 65535) cfg.valkeyPort = cast(ushort)p;
        } else if (shmAsciiEqualsCI(k, "bob_endpoint") || shmAsciiEqualsCI(k, "MECH_COM_BOB_ENDPOINT")) {
            if (v.length == 0 || shmAsciiEqualsCI(v, "disabled") || shmAsciiEqualsCI(v, "off") || v == "0") {
                cfg.bobEnabled = false;
                cfg.bobIpHostOrder = 0;
                cfg.bobPort = 0;
                shmCopyFixedStr(cfg.bobEndpointStr, "disabled");
            } else {
                uint bIp = 0;
                ushort bPort = 52099;
                if (parseEndpointIpPort(v, bIp, bPort, 52099)) {
                    cfg.bobEnabled = true;
                    cfg.bobIpHostOrder = bIp;
                    cfg.bobPort = bPort;
                    shmCopyFixedStr(cfg.bobEndpointStr, v);
                }
            }
        }
    }
    return true;
}

// ============================================================================
// Per-Peer Adaptive 40 ms Jitter Ring Buffer & Codec State (@nogc nothrow)
// ============================================================================
enum int kJitterRingCap   = 8; // 8 x 20ms = 160ms max ring capacity
enum int kJitterTargetPkt = 2; // 2 x 20ms = 40ms target jitter cushion
enum int kJitterMaxPkt    = 4; // 4 x 20ms = 80ms drift ceiling

struct JitterFrame {
    ubyte[INTERCOM_MAX_OPUS_BYTES] data;
    ushort len   = 0;
    ushort seq   = 0;
    ubyte  flags = 0;
    bool   valid = false;
}

struct BeltpackPeer {
    bool         active       = false;
    bool         primed       = false;
    ubyte        nodeId       = 0;
    ubyte        channelGroup = 1; // 1..4 (CH 01..CH 04)
    ubyte        lastFlags    = 0;
    ushort       lastRmsQ15   = 0;
    ushort       txSeq        = 0;
    ushort       expectedSeq  = 0;
    int          plcRun       = 0;
    ulong        lastRxNs     = 0;
    ulong        rxPackets    = 0;
    ulong        txPackets    = 0;
    sockaddr_in  addr;

    OpusDecoder* dec = null;
    OpusEncoder* enc = null;

    JitterFrame[kJitterRingCap] ring;
    int          queuedCount = 0;

    void resetJitter() @nogc nothrow {
        for (int i = 0; i < kJitterRingCap; ++i) {
            ring[i].valid = false;
            ring[i].len   = 0;
        }
        queuedCount = 0;
        primed      = false;
        plcRun      = 0;
    }

    void pushPacket(ushort seq, ubyte flags, const(ubyte)* payload, ushort len) @nogc nothrow {
        if (len == 0 || len > INTERCOM_MAX_OPUS_BYTES) return;
        int idx = cast(int)(seq & (kJitterRingCap - 1));
        if (!primed && queuedCount == 0) {
            expectedSeq = seq;
        }
        if (!ring[idx].valid) {
            queuedCount++;
        }
        memcpy(ring[idx].data.ptr, payload, len);
        ring[idx].len   = len;
        ring[idx].seq   = seq;
        ring[idx].flags = flags;
        ring[idx].valid = true;

        while (queuedCount > kJitterMaxPkt) {
            int dropIdx = cast(int)(expectedSeq & (kJitterRingCap - 1));
            if (ring[dropIdx].valid && ring[dropIdx].seq == expectedSeq) {
                ring[dropIdx].valid = false;
                queuedCount--;
            }
            expectedSeq = cast(ushort)(expectedSeq + 1);
        }

        if (!primed && queuedCount >= kJitterTargetPkt) {
            primed = true;
        }
    }

    /// Pop or PLC-conceal one 20ms (960-sample @ 48kHz) PCM frame into pcmOut.
    bool popAudio960(ref float[INTERCOM_PACKET_SAMPS] pcmOut) @nogc nothrow {
        if (!active || dec is null || !primed) {
            memset(pcmOut.ptr, 0, pcmOut.sizeof);
            return false;
        }

        int idx = cast(int)(expectedSeq & (kJitterRingCap - 1));
        if (ring[idx].valid && ring[idx].seq == expectedSeq) {
            ubyte flags = ring[idx].flags;
            int n = opus_decode_float(dec, ring[idx].data.ptr, ring[idx].len, pcmOut.ptr, INTERCOM_PACKET_SAMPS, 0);
            ring[idx].valid = false;
            if (queuedCount > 0) queuedCount--;
            expectedSeq = cast(ushort)(expectedSeq + 1);
            plcRun = 0;

            if (n != INTERCOM_PACKET_SAMPS || (flags & FLAG_MUTED) != 0) {
                memset(pcmOut.ptr, 0, pcmOut.sizeof);
                return false;
            }
            return true;
        }

        ushort nextSeq = cast(ushort)(expectedSeq + 1);
        int nextIdx = cast(int)(nextSeq & (kJitterRingCap - 1));
        if (ring[nextIdx].valid && ring[nextIdx].seq == nextSeq) {
            int n = opus_decode_float(dec, ring[nextIdx].data.ptr, ring[nextIdx].len, pcmOut.ptr, INTERCOM_PACKET_SAMPS, 1);
            expectedSeq = nextSeq;
            plcRun = 0;
            if (n != INTERCOM_PACKET_SAMPS || (lastFlags & FLAG_MUTED) != 0) {
                memset(pcmOut.ptr, 0, pcmOut.sizeof);
                return false;
            }
            return true;
        }

        if (plcRun < 2 && (lastFlags & FLAG_MUTED) == 0) {
            plcRun++;
            expectedSeq = cast(ushort)(expectedSeq + 1);
            int n = opus_decode_float(dec, null, 0, pcmOut.ptr, INTERCOM_PACKET_SAMPS, 0);
            if (n == INTERCOM_PACKET_SAMPS) {
                return true;
            }
        }

        if (queuedCount > 0) {
            for (ushort step = 1; step < 64; ++step) {
                ushort cand = cast(ushort)(expectedSeq + step);
                int cIdx = cast(int)(cand & (kJitterRingCap - 1));
                if (ring[cIdx].valid && ring[cIdx].seq == cand) {
                    expectedSeq = cand;
                    break;
                }
            }
        } else {
            primed = false;
        }
        memset(pcmOut.ptr, 0, pcmOut.sizeof);
        return false;
    }
}

// ============================================================================
// Lock-Free Telemetry Snapshot Shared Between @nogc Audio Loop & SHM Sync
// ============================================================================
struct PeerTelemAtomics {
    shared uint online;
    shared uint nodeId;
    shared uint channelGroup;
    shared uint muted;
    shared uint rxMuted;
    shared uint pttActive;
    shared uint rmsQ15;
    shared uint peerIpHostOrder;
    shared uint peerPortHostOrder;
    shared uint rxPkts;
    shared uint txPkts;
}

shared bool g_running = true;
__gshared PeerTelemAtomics[INTERCOM_MAX_PEERS] g_telem;
shared uint g_activePeersCount = 0;

shared uint   g_transcriptSeq = 0;
__gshared char[240] g_lastTranscript = 0;
shared double g_candidateVal = 0.0;

extern (C) void onSignal(int) @nogc nothrow {
    atomicStore!(MemoryOrder.rel)(g_running, false);
}

private ulong monoNs() @nogc nothrow {
    timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return cast(ulong)ts.tv_sec * 1_000_000_000UL + cast(ulong)ts.tv_nsec;
}

pragma(inline, true)
private float softLimitMix(float x) @nogc nothrow pure {
    enum float kKnee = 0.72f;
    enum float kCeil = 0.89125094f;
    enum float kSpan = kCeil - kKnee;
    if (!(x == x)) return 0.0f;
    if (x > kKnee)  return kKnee + kSpan * tanhf((x - kKnee) / kSpan);
    if (x < -kKnee) return -kKnee - kSpan * tanhf((-x - kKnee) / kSpan);
    return x;
}

private int rmsQ15ToPct(uint q15) @nogc nothrow {
    if (q15 < 90) return 0;
    float norm = sqrtf(cast(float)q15 / 6500.0f) * 100.0f;
    int pct = cast(int)(norm + 0.5f);
    if (pct < 2)   pct = 0;
    if (pct > 100) pct = 100;
    return pct;
}

private void publishTranscriptAndCandidate(const(char)* textPtr, size_t textLen, bool hasExplicitCand, double explicitCand) @nogc nothrow {
    size_t tLen = textLen < 239 ? textLen : 239;
    uint s0 = atomicLoad!(MemoryOrder.acq)(g_transcriptSeq);
    uint odd = (s0 & 1u) != 0 ? s0 : (s0 + 1u);
    atomicStore!(MemoryOrder.rel)(g_transcriptSeq, odd);
    memset(g_lastTranscript.ptr, 0, g_lastTranscript.sizeof);
    if (textPtr !is null && tLen > 0) {
        memcpy(g_lastTranscript.ptr, textPtr, tLen);
    }
    if (hasExplicitCand) {
        atomicStore!(MemoryOrder.rel)(g_candidateVal, explicitCand);
    } else if (textPtr !is null && tLen > 0) {
        double cand = 0.0;
        if (extractFirstFloat(textPtr, tLen, cand)) {
            atomicStore!(MemoryOrder.rel)(g_candidateVal, cand);
        }
    }
    atomicStore!(MemoryOrder.rel)(g_transcriptSeq, odd + 1u);
}

/// Compute per-peer Mix-Minus frame (`groupSum[ch] - peerPcm[i]`) cleanly (`@nogc nothrow`).
private void computePeerMixMinusFrame(
    const ref float[INTERCOM_PACKET_SAMPS] groupSumCh,
    const ref float[INTERCOM_PACKET_SAMPS] selfPcm,
    bool subtractSelf,
    ref float[INTERCOM_PACKET_SAMPS] mixMinusOut
) @nogc nothrow {
    if (subtractSelf) {
        for (size_t s = 0; s < INTERCOM_PACKET_SAMPS; ++s) {
            mixMinusOut[s] = softLimitMix(groupSumCh[s] - selfPcm[s]);
        }
    } else {
        for (size_t s = 0; s < INTERCOM_PACKET_SAMPS; ++s) {
            mixMinusOut[s] = softLimitMix(groupSumCh[s]);
        }
    }
}

private ptrdiff_t findOrAssignPeerSlot(
    ref BeltpackPeer[INTERCOM_MAX_PEERS] peers,
    ubyte nodeId,
    const ref sockaddr_in srcAddr,
    ulong nowNs,
    ulong peerTimeoutNs
) @nogc nothrow {
    ptrdiff_t freeIdx = -1;
    ptrdiff_t oldestIdx = 0;
    ulong oldestRxNs = ulong.max;

    for (size_t i = 0; i < INTERCOM_MAX_PEERS; ++i) {
        const bool isLive = peers[i].active && (nowNs - peers[i].lastRxNs) <= peerTimeoutNs;
        if (isLive) {
            if (peers[i].nodeId == nodeId &&
                peers[i].addr.sin_addr.s_addr == srcAddr.sin_addr.s_addr) {
                if (peers[i].addr.sin_port != srcAddr.sin_port) {
                    // Same beltpack restarted with a new ephemeral UDP port -> rebind slot cleanly in-place
                    peers[i].resetJitter();
                    peers[i].addr = srcAddr;
                    if (peers[i].dec !is null) opus_decoder_init(peers[i].dec, INTERCOM_SAMPLE_RATE, 1);
                }
                return cast(ptrdiff_t)i;
            }
            if (peers[i].lastRxNs < oldestRxNs) {
                oldestRxNs = peers[i].lastRxNs;
                oldestIdx = cast(ptrdiff_t)i;
            }
        } else if (freeIdx < 0) {
            freeIdx = cast(ptrdiff_t)i;
        }
    }

    const ptrdiff_t chosen = (freeIdx >= 0) ? freeIdx : oldestIdx;
    peers[chosen].resetJitter();
    peers[chosen].active       = true;
    peers[chosen].nodeId       = nodeId;
    peers[chosen].channelGroup = 1;
    peers[chosen].lastFlags    = 0;
    peers[chosen].lastRmsQ15   = 0;
    peers[chosen].txSeq        = 0;
    peers[chosen].rxPackets    = 0;
    peers[chosen].txPackets    = 0;
    peers[chosen].addr         = srcAddr;
    if (peers[chosen].dec !is null) {
        opus_decoder_init(peers[chosen].dec, INTERCOM_SAMPLE_RATE, 1);
    }
    if (peers[chosen].enc !is null) {
        opus_encoder_init(peers[chosen].enc, INTERCOM_SAMPLE_RATE, 1, OPUS_APPLICATION_VOIP);
        configureVoipOpusEncoder(peers[chosen].enc);
    }
    return chosen;
}

private void drainHubIncoming(
    int sockFd,
    ref BeltpackPeer[INTERCOM_MAX_PEERS] peers,
    ref ubyte[INTERCOM_MAX_UDP_PACKET] rxBuf,
    ref ubyte[INTERCOM_MAX_UDP_PACKET] txBuf,
    ubyte maxChannels,
    ulong peerTimeoutNs
) @nogc nothrow {
    while (true) {
        sockaddr_in srcAddr;
        socklen_t addrLen = cast(socklen_t)srcAddr.sizeof;
        ptrdiff_t n = recvfrom(sockFd, rxBuf.ptr, rxBuf.length, 0, cast(sockaddr*)&srcAddr, &addrLen);
        if (n < 0) {
            int e = errno;
            if (e == EINTR) continue;
            break;
        }
        if (n < cast(ptrdiff_t)IntercomPacketHeader.sizeof) continue;

        IntercomPacketHeader hdr = void;
        memcpy(&hdr, rxBuf.ptr, IntercomPacketHeader.sizeof);
        if (hdr.magic != INTERCOM_MAGIC || hdr.version_ != INTERCOM_VERSION) continue;
        if (IntercomPacketHeader.sizeof + cast(size_t)hdr.payload_len > cast(size_t)n) continue;

        const size_t totalPktLen = IntercomPacketHeader.sizeof + cast(size_t)hdr.payload_len;

        // Optional external BOB plugin socket tap (pkt_channel = 0x02; strict no-op when unplugged)
        if (hdr.pkt_channel == PKT_CHANNEL_BOB_PLUGIN_TAP) {
            if (!g_cfg.bobEnabled || g_cfg.bobIpHostOrder == 0 || g_cfg.bobPort == 0) {
                continue; // Unplugged -> zero-cost no-op
            }
            const uint srcIpH   = ntohl(srcAddr.sin_addr.s_addr);
            const ushort srcPrt = ntohs(srcAddr.sin_port);
            if (srcIpH == g_cfg.bobIpHostOrder && srcPrt == g_cfg.bobPort) {
                // Return packet from external BOB plugin -> route advisory RPC/text or audio to crew
                if (hdr.pkt_type == PKT_TEXT_UTF8 && hdr.payload_len > 0) {
                    const(char)* tPtr = cast(const(char)*)(rxBuf.ptr + IntercomPacketHeader.sizeof);
                    publishTranscriptAndCandidate(tPtr, hdr.payload_len, false, 0.0);
                } else if (hdr.pkt_type == PKT_CANDIDATE_RPC && hdr.payload_len >= IntercomCandidateRpcEnvelope.sizeof) {
                    IntercomCandidateRpcEnvelope rpc = void;
                    memcpy(&rpc, rxBuf.ptr + IntercomPacketHeader.sizeof, IntercomCandidateRpcEnvelope.sizeof);
                    rpc.utterance[239] = 0;
                    publishTranscriptAndCandidate(rpc.utterance.ptr, strlen(rpc.utterance.ptr), true, rpc.candidate_num);
                }
            } else if (hdr.node_id >= 1 && hdr.node_id <= 254) {
                sockaddr_in bobAddr;
                memset(&bobAddr, 0, bobAddr.sizeof);
                bobAddr.sin_family      = AF_INET;
                bobAddr.sin_port        = htons(g_cfg.bobPort);
                bobAddr.sin_addr.s_addr = htonl(g_cfg.bobIpHostOrder);
                sendto(sockFd, rxBuf.ptr, totalPktLen, 0, cast(const(sockaddr)*)&bobAddr, cast(socklen_t)bobAddr.sizeof);
            }
            continue;
        }

        if (hdr.pkt_channel != PKT_CHANNEL_CREW_INTERCOM && hdr.pkt_channel != 0) continue;
        if (hdr.node_id < 1 || hdr.node_id > 254) continue;

        const ulong nowNs = monoNs();
        const ptrdiff_t slot = findOrAssignPeerSlot(peers, hdr.node_id, srcAddr, nowNs, peerTimeoutNs);
        if (slot < 0) continue;
        const size_t pIdx = cast(size_t)slot;

        const ubyte chGrp = (hdr.channel_group >= 1 && hdr.channel_group <= maxChannels)
            ? hdr.channel_group : 1;

        peers[pIdx].addr         = srcAddr;
        peers[pIdx].nodeId       = hdr.node_id;
        peers[pIdx].channelGroup = chGrp;
        peers[pIdx].lastRxNs     = nowNs;
        peers[pIdx].lastFlags    = hdr.flags;
        peers[pIdx].lastRmsQ15   = ((hdr.flags & FLAG_MUTED) != 0) ? 0 : hdr.rms_q15;
        peers[pIdx].rxPackets++;

        if (hdr.pkt_type == PKT_HEARTBEAT) {
            ubyte activeCnt = 0;
            for (size_t k = 0; k < INTERCOM_MAX_PEERS; ++k) {
                if (peers[k].active &&
                    (nowNs - peers[k].lastRxNs) <= peerTimeoutNs &&
                    peers[k].channelGroup == chGrp) {
                    activeCnt++;
                }
            }
            IntercomPacketHeader replyHdr;
            replyHdr.magic         = INTERCOM_MAGIC;
            replyHdr.version_      = INTERCOM_VERSION;
            replyHdr.pkt_type      = PKT_HEARTBEAT;
            replyHdr.node_id       = HUB_NODE_ID; // 0 = Mech-Com Mix-Minus Hub
            replyHdr.channel_group = chGrp;
            replyHdr.pkt_channel   = PKT_CHANNEL_CREW_INTERCOM;
            replyHdr.flags         = 0;
            replyHdr.seq           = hdr.seq;
            replyHdr.rms_q15       = 0;
            replyHdr.payload_len   = cast(ushort)IntercomHeartbeatPayload.sizeof;

            IntercomHeartbeatPayload hbOut;
            if (hdr.payload_len >= IntercomHeartbeatPayload.sizeof) {
                memcpy(&hbOut, rxBuf.ptr + IntercomPacketHeader.sizeof, IntercomHeartbeatPayload.sizeof);
            }
            hbOut.active_peers = activeCnt;
            hbOut.hub_flags    = HUB_FLAG_INTERCOM_ACTIVE;

            memcpy(txBuf.ptr, &replyHdr, IntercomPacketHeader.sizeof);
            memcpy(txBuf.ptr + IntercomPacketHeader.sizeof, &hbOut, IntercomHeartbeatPayload.sizeof);
            sendto(sockFd, txBuf.ptr, IntercomPacketHeader.sizeof + IntercomHeartbeatPayload.sizeof,
                   0, cast(const(sockaddr)*)&srcAddr, cast(socklen_t)srcAddr.sizeof);
        } else if (hdr.pkt_type == PKT_AUDIO_OPUS) {
            peers[pIdx].pushPacket(hdr.seq, hdr.flags, rxBuf.ptr + IntercomPacketHeader.sizeof, hdr.payload_len);
            // If optional external BOB tap is enabled and operator asserts FLAG_PTT_BOB, mirror tapped frame on channel 0x02
            if (g_cfg.bobEnabled && (hdr.flags & FLAG_PTT_BOB) != 0 && g_cfg.bobIpHostOrder != 0 && g_cfg.bobPort != 0) {
                IntercomPacketHeader tapHdr = hdr;
                tapHdr.pkt_channel = PKT_CHANNEL_BOB_PLUGIN_TAP;
                memcpy(txBuf.ptr, &tapHdr, IntercomPacketHeader.sizeof);
                memcpy(txBuf.ptr + IntercomPacketHeader.sizeof, rxBuf.ptr + IntercomPacketHeader.sizeof, hdr.payload_len);
                sockaddr_in bobAddr;
                memset(&bobAddr, 0, bobAddr.sizeof);
                bobAddr.sin_family      = AF_INET;
                bobAddr.sin_port        = htons(g_cfg.bobPort);
                bobAddr.sin_addr.s_addr = htonl(g_cfg.bobIpHostOrder);
                sendto(sockFd, txBuf.ptr, totalPktLen, 0, cast(const(sockaddr)*)&bobAddr, cast(socklen_t)bobAddr.sizeof);
            }
        } else if (hdr.pkt_type == PKT_TEXT_UTF8 && hdr.payload_len > 0) {
            const(char)* tPtr = cast(const(char)*)(rxBuf.ptr + IntercomPacketHeader.sizeof);
            publishTranscriptAndCandidate(tPtr, hdr.payload_len, false, 0.0);
        } else if (hdr.pkt_type == PKT_CANDIDATE_RPC && hdr.payload_len >= IntercomCandidateRpcEnvelope.sizeof) {
            IntercomCandidateRpcEnvelope rpc = void;
            memcpy(&rpc, rxBuf.ptr + IntercomPacketHeader.sizeof, IntercomCandidateRpcEnvelope.sizeof);
            rpc.utterance[239] = 0;
            publishTranscriptAndCandidate(rpc.utterance.ptr, strlen(rpc.utterance.ptr), true, rpc.candidate_num);
        }
    }
}

private void runAudioHubLoop(int sockFd, ref BeltpackPeer[INTERCOM_MAX_PEERS] peers, pa_simple* localPlay) @nogc nothrow {
    enum ulong kTickNs = 20_000_000UL;
    const ulong peerTimeoutNs = cast(ulong)g_cfg.peerTimeoutMs * 1_000_000UL;
    const ubyte maxCh = (g_cfg.channelGroups >= 1 && g_cfg.channelGroups <= INTERCOM_CHANNEL_GROUPS)
        ? g_cfg.channelGroups : INTERCOM_CHANNEL_GROUPS;

    ulong nextWakeNs = monoNs();

    float[INTERCOM_PACKET_SAMPS][INTERCOM_MAX_PEERS] peerPcm = void;
    bool[INTERCOM_MAX_PEERS] peerHasSignal = void;
    float[INTERCOM_PACKET_SAMPS][INTERCOM_CHANNEL_GROUPS] groupSum = void;
    float[INTERCOM_PACKET_SAMPS] monitorSum = void;
    float[INTERCOM_PACKET_SAMPS] mixMinus = void;
    ubyte[INTERCOM_MAX_UDP_PACKET] rxBuf = void;
    ubyte[INTERCOM_MAX_UDP_PACKET] txBuf = void;

    while (atomicLoad!(MemoryOrder.acq)(g_running)) {
        drainHubIncoming(sockFd, peers, rxBuf, txBuf, maxCh, peerTimeoutNs);

        const ulong tickNowNs = monoNs();
        memset(groupSum.ptr, 0, groupSum.sizeof);
        memset(monitorSum.ptr, 0, monitorSum.sizeof);
        uint activeCount = 0;

        for (size_t i = 0; i < INTERCOM_MAX_PEERS; ++i) {
            if (peers[i].active && (tickNowNs - peers[i].lastRxNs) > peerTimeoutNs) {
                peers[i].active     = false;
                peers[i].lastRmsQ15 = 0;
                peers[i].resetJitter();
            }

            if (peers[i].active) {
                activeCount++;
                const size_t gIdx = (peers[i].channelGroup >= 1 && peers[i].channelGroup <= maxCh)
                    ? cast(size_t)(peers[i].channelGroup - 1) : 0;
                bool hasSig = peers[i].popAudio960(peerPcm[i]);
                peerHasSignal[i] = hasSig;
                if (hasSig) {
                    if (peers[i].lastRmsQ15 == 0) {
                        peers[i].lastRmsQ15 = computeRmsQ15(peerPcm[i].ptr, INTERCOM_PACKET_SAMPS);
                    }
                    for (size_t s = 0; s < INTERCOM_PACKET_SAMPS; ++s) {
                        const float sample = peerPcm[i][s];
                        groupSum[gIdx][s] += sample;
                        monitorSum[s]     += sample;
                    }
                }
            } else {
                peerHasSignal[i] = false;
            }

            atomicStore!(MemoryOrder.rel)(g_telem[i].online,            peers[i].active ? 1u : 0u);
            atomicStore!(MemoryOrder.rel)(g_telem[i].nodeId,            peers[i].active ? cast(uint)peers[i].nodeId : 0u);
            atomicStore!(MemoryOrder.rel)(g_telem[i].channelGroup,      peers[i].active ? cast(uint)peers[i].channelGroup : 0u);
            atomicStore!(MemoryOrder.rel)(g_telem[i].muted,             (peers[i].active && (peers[i].lastFlags & FLAG_MUTED) != 0) ? 1u : 0u);
            atomicStore!(MemoryOrder.rel)(g_telem[i].rxMuted,           (peers[i].active && (peers[i].lastFlags & FLAG_RX_MUTED) != 0) ? 1u : 0u);
            atomicStore!(MemoryOrder.rel)(g_telem[i].pttActive,         (peers[i].active && (peers[i].lastFlags & FLAG_PTT_BOB) != 0) ? 1u : 0u);
            atomicStore!(MemoryOrder.rel)(g_telem[i].rmsQ15,            peers[i].active ? cast(uint)peers[i].lastRmsQ15 : 0u);
            atomicStore!(MemoryOrder.rel)(g_telem[i].peerIpHostOrder,   peers[i].active ? ntohl(peers[i].addr.sin_addr.s_addr) : 0u);
            atomicStore!(MemoryOrder.rel)(g_telem[i].peerPortHostOrder, peers[i].active ? cast(uint)ntohs(peers[i].addr.sin_port) : 0u);
            atomicStore!(MemoryOrder.rel)(g_telem[i].rxPkts,            cast(uint)peers[i].rxPackets);
            atomicStore!(MemoryOrder.rel)(g_telem[i].txPkts,            cast(uint)peers[i].txPackets);
        }
        atomicStore!(MemoryOrder.rel)(g_activePeersCount, activeCount);

        for (size_t i = 0; i < INTERCOM_MAX_PEERS; ++i) {
            if (!peers[i].active || peers[i].enc is null) continue;

            const ubyte chGrp = (peers[i].channelGroup >= 1 && peers[i].channelGroup <= maxCh)
                ? peers[i].channelGroup : 1;
            const size_t gIdx = cast(size_t)(chGrp - 1);

            computePeerMixMinusFrame(groupSum[gIdx], peerPcm[i], peerHasSignal[i], mixMinus);

            ushort mixRms = computeRmsQ15(mixMinus.ptr, INTERCOM_PACKET_SAMPS);
            int opusBytes = opus_encode_float(
                peers[i].enc,
                mixMinus.ptr,
                INTERCOM_PACKET_SAMPS,
                txBuf.ptr + IntercomPacketHeader.sizeof,
                INTERCOM_MAX_OPUS_BYTES
            );

            if (opusBytes > 0) {
                IntercomPacketHeader outHdr;
                outHdr.magic         = INTERCOM_MAGIC;
                outHdr.version_      = INTERCOM_VERSION;
                outHdr.pkt_type      = PKT_AUDIO_OPUS;
                outHdr.node_id       = HUB_NODE_ID;
                outHdr.channel_group = chGrp;
                outHdr.pkt_channel   = PKT_CHANNEL_CREW_INTERCOM;
                outHdr.flags         = FLAG_PREFILTERED_DSP;
                outHdr.seq           = peers[i].txSeq++;
                outHdr.rms_q15       = mixRms;
                outHdr.payload_len   = cast(ushort)opusBytes;

                memcpy(txBuf.ptr, &outHdr, IntercomPacketHeader.sizeof);
                sendto(
                    sockFd,
                    txBuf.ptr,
                    IntercomPacketHeader.sizeof + cast(size_t)opusBytes,
                    0,
                    cast(const(sockaddr)*)&peers[i].addr,
                    cast(socklen_t)peers[i].addr.sizeof
                );
                peers[i].txPackets++;
            }
        }

        if (localPlay !is null) {
            float[INTERCOM_PACKET_SAMPS] monBuf = void;
            for (size_t s = 0; s < INTERCOM_PACKET_SAMPS; ++s) {
                monBuf[s] = softLimitMix(monitorSum[s]);
            }
            int paErr = 0;
            pa_simple_write(localPlay, monBuf.ptr, monBuf.sizeof, &paErr);
        }

        nextWakeNs += kTickNs;
        while (atomicLoad!(MemoryOrder.acq)(g_running)) {
            ulong curNs = monoNs();
            if (curNs >= nextWakeNs) break;
            ulong remNs = nextWakeNs - curNs;
            if (remNs > 1_500_000UL) {
                pollfd pfd;
                pfd.fd      = sockFd;
                pfd.events  = POLLIN;
                pfd.revents = 0;
                int waitMs  = cast(int)((remNs - 500_000UL) / 1_000_000UL);
                if (waitMs < 1) waitMs = 1;
                if (poll(&pfd, 1, waitMs) > 0) {
                    drainHubIncoming(sockFd, peers, rxBuf, txBuf, maxCh, peerTimeoutNs);
                }
            } else {
                timespec tsWake;
                tsWake.tv_sec  = cast(typeof(tsWake.tv_sec))(nextWakeNs / 1_000_000_000UL);
                tsWake.tv_nsec = cast(typeof(tsWake.tv_nsec))(nextWakeNs % 1_000_000_000UL);
                clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &tsWake, null);
                drainHubIncoming(sockFd, peers, rxBuf, txBuf, maxCh, peerTimeoutNs);
                break;
            }
        }
    }
}

// ============================================================================
// Decoupled Telemetry & Dead-Man Heartbeat Lease Thread (/dev/shm/mech_gvl)
// ============================================================================
private void syncComTagsOnce(
    MechShmLayout* shm,
    ref long comHeartbeat,
    ref uint[INTERCOM_MAX_PEERS] prevOnline,
    ref uint[INTERCOM_MAX_PEERS] prevNodeId,
    ref uint[INTERCOM_MAX_PEERS] prevChan,
    ref uint[INTERCOM_MAX_PEERS] prevMuted,
    ref uint[INTERCOM_MAX_PEERS] prevRxMuted,
    ref char[4096] vkPipe,
    out size_t vkLen,
    bool quietLogs = false
) nothrow @nogc {
    ulong nowNs = monoNs();
    long totalOnlineBeltpacks = 0;
    comHeartbeat++;
    vkLen = 0;

    uint[INTERCOM_CHANNEL_GROUPS] grpOnlineCnt  = 0;
    uint[INTERCOM_CHANNEL_GROUPS] grpUnmutedCnt = 0;
    double[INTERCOM_CHANNEL_GROUPS] grpRmsSqSum = 0.0;
    uint[INTERCOM_CHANNEL_GROUPS] grpFirstNode  = 0;
    uint[INTERCOM_CHANNEL_GROUPS] grpFirstIp    = 0;

    bool bp1Online   = false;
    bool bp2Online   = false;
    bool bp1MicMuted = false;
    bool bp2MicMuted = false;
    bool bp1RxMuted  = false;
    bool bp2RxMuted  = false;
    bool anyPtt      = false;

    const uint wantBp1 = g_cfg.beltpack1Id;
    const uint wantBp2 = g_cfg.beltpack2Id;

    for (size_t s = 0; s < INTERCOM_MAX_PEERS; ++s) {
        uint onl     = atomicLoad!(MemoryOrder.acq)(g_telem[s].online);
        uint nid     = atomicLoad!(MemoryOrder.acq)(g_telem[s].nodeId);
        uint cgrp    = atomicLoad!(MemoryOrder.acq)(g_telem[s].channelGroup);
        uint muted   = atomicLoad!(MemoryOrder.acq)(g_telem[s].muted);
        uint rxMuted = atomicLoad!(MemoryOrder.acq)(g_telem[s].rxMuted);
        uint ptt     = atomicLoad!(MemoryOrder.acq)(g_telem[s].pttActive);
        uint q15     = atomicLoad!(MemoryOrder.acq)(g_telem[s].rmsQ15);
        uint ipH     = atomicLoad!(MemoryOrder.acq)(g_telem[s].peerIpHostOrder);
        uint portH   = atomicLoad!(MemoryOrder.acq)(g_telem[s].peerPortHostOrder);
        uint rxP     = atomicLoad!(MemoryOrder.acq)(g_telem[s].rxPkts);
        uint txP     = atomicLoad!(MemoryOrder.acq)(g_telem[s].txPkts);

        if (!quietLogs && (onl != prevOnline[s] ||
            (onl && (nid != prevNodeId[s] || cgrp != prevChan[s] || muted != prevMuted[s] || rxMuted != prevRxMuted[s])))) {
            if (onl && !prevOnline[s]) {
                printf("[MECH-COMD] Slot %zu ONLINE: UNIT .%u (%u.%u.%u.%u:%u) -> CH %02u mic_muted=%u rx_muted=%u\n",
                       s, nid, (ipH >> 24) & 0xFF, (ipH >> 16) & 0xFF, (ipH >> 8) & 0xFF, ipH & 0xFF, portH, cgrp, muted, rxMuted);
            } else if (onl && prevOnline[s]) {
                printf("[MECH-COMD] Slot %zu UPDATE: UNIT .%u (%u.%u.%u.%u:%u) -> CH %02u mic_muted=%u rx_muted=%u\n",
                       s, nid, (ipH >> 24) & 0xFF, (ipH >> 16) & 0xFF, (ipH >> 8) & 0xFF, ipH & 0xFF, portH, cgrp, muted, rxMuted);
            } else {
                printf("[MECH-COMD] Slot %zu OFFLINE: UNIT .%u (was CH %02u)\n",
                       s, prevNodeId[s], prevChan[s]);
            }
            fflush(stdout);
            prevOnline[s]  = onl;
            prevNodeId[s]  = nid;
            prevChan[s]    = cgrp;
            prevMuted[s]   = muted;
            prevRxMuted[s] = rxMuted;
        }

        if (onl) {
            totalOnlineBeltpacks++;
            if (nid == wantBp1 || (!bp1Online && nid != wantBp2)) {
                bp1Online   = true;
                bp1MicMuted = (muted != 0);
                bp1RxMuted  = (rxMuted != 0);
            } else if (nid == wantBp2 || !bp2Online) {
                bp2Online   = true;
                bp2MicMuted = (muted != 0);
                bp2RxMuted  = (rxMuted != 0);
            }
            if (ptt != 0) anyPtt = true;

            size_t gIdx = (cgrp >= 1 && cgrp <= INTERCOM_CHANNEL_GROUPS) ? cast(size_t)(cgrp - 1) : 0;
            if (grpOnlineCnt[gIdx] == 0) {
                grpFirstNode[gIdx] = nid;
                grpFirstIp[gIdx]   = ipH;
            }
            grpOnlineCnt[gIdx]++;
            if (!muted) {
                grpUnmutedCnt[gIdx]++;
                double dq = cast(double)q15;
                grpRmsSqSum[gIdx] += dq * dq;
            }

            if (g_cfg.valkeyEnabled) {
                int wp = snprintf(
                    vkPipe.ptr + vkLen,
                    vkPipe.length - vkLen,
                    "HSET mech_com:peers slot_%zu \"unit=.%u ch=%u ip=%u.%u.%u.%u:%u rms=%u mic_muted=%u rx_muted=%u rx=%u tx=%u\"\r\n",
                    s, nid, cgrp,
                    (ipH >> 24) & 0xFF, (ipH >> 16) & 0xFF, (ipH >> 8) & 0xFF, ipH & 0xFF, portH,
                    q15, muted, rxMuted, rxP, txP
                );
                if (wp > 0 && vkLen + cast(size_t)wp < vkPipe.length) vkLen += cast(size_t)wp;
            }
        } else if (g_cfg.valkeyEnabled) {
            int wp = snprintf(vkPipe.ptr + vkLen, vkPipe.length - vkLen, "HDEL mech_com:peers slot_%zu\r\n", s);
            if (wp > 0 && vkLen + cast(size_t)wp < vkPipe.length) vkLen += cast(size_t)wp;
        }
    }

    int maxMasterPct = 0;
    for (int ch = 0; ch < INTERCOM_CHANNEL_GROUPS; ++ch) {
        const uint cnt   = grpOnlineCnt[ch];
        const uint onl   = (cnt > 0) ? 1u : 0u;
        const uint muted = (cnt > 0 && grpUnmutedCnt[ch] == 0) ? 1u : 0u;
        uint combQ15     = cast(uint)(sqrtf(cast(float)grpRmsSqSum[ch]) + 0.5f);
        if (combQ15 > 32767u) combQ15 = 32767u;
        const int pct    = (onl && !muted) ? rmsQ15ToPct(combQ15) : 0;
        if (pct > maxMasterPct) maxMasterPct = pct;

        char[64] hsLabel = 0;
        const(char)* chTitle = g_cfg.channelNames[ch].ptr;
        const uint ipH = grpFirstIp[ch];
        if (cnt == 0) {
            snprintf(hsLabel.ptr, hsLabel.length, "%s (Standby)", chTitle);
        } else if (cnt == 1) {
            snprintf(hsLabel.ptr, hsLabel.length, "%s: UNIT .%u (%u.%u.%u.%u)",
                     chTitle, grpFirstNode[ch],
                     (ipH >> 24) & 0xFF, (ipH >> 16) & 0xFF, (ipH >> 8) & 0xFF, ipH & 0xFF);
        } else {
            snprintf(hsLabel.ptr, hsLabel.length, "%s: %u Units (UNIT .%u +%u)",
                     chTitle, cnt, grpFirstNode[ch], cnt - 1);
        }

        if (shm !is null) {
            char[32] kOnl = 0, kRms = 0, kMut = 0, kHs = 0, rmsStr = 0;
            int n1 = snprintf(kOnl.ptr, kOnl.length, "COM.ch%d_online",  ch);
            int n2 = snprintf(kRms.ptr, kRms.length, "COM.ch%d_mic_rms", ch);
            int n3 = snprintf(kMut.ptr, kMut.length, "COM.ch%d_muted",   ch);
            int n4 = snprintf(kHs.ptr,  kHs.length,  "COM.ch%d_headset", ch);
            snprintf(rmsStr.ptr, rmsStr.length, "%d", pct);

            if (n1 > 0) shmWriteSidecarSlot(shm, kOnl[0 .. cast(size_t)n1], onl ? 1.0 : 0.0, onl ? 1 : 0, onl ? "true" : "false", nowNs);
            if (n2 > 0) shmWriteSidecarSlot(shm, kRms[0 .. cast(size_t)n2], cast(double)pct, pct, rmsStr.ptr, nowNs);
            if (n3 > 0) shmWriteSidecarSlot(shm, kMut[0 .. cast(size_t)n3], muted ? 1.0 : 0.0, muted ? 1 : 0, muted ? "true" : "false", nowNs);
            if (n4 > 0) shmWriteSidecarSlot(shm, kHs[0 .. cast(size_t)n4],  0.0, 0, hsLabel.ptr, nowNs);
        }
    }

    if (shm !is null) {
        char[32] cntStr = 0;
        snprintf(cntStr.ptr, cntStr.length, "%lld", cast(long)totalOnlineBeltpacks);
        shmWriteSidecarSlot(shm, COM_TAG_ONLINE_HEADSETS, cast(double)totalOnlineBeltpacks, totalOnlineBeltpacks, cntStr.ptr, nowNs);

        shmWriteSidecarSlot(shm, COM_TAG_BP1_ONLINE,    bp1Online   ? 1.0 : 0.0, bp1Online   ? 1 : 0, bp1Online   ? "true" : "false", nowNs);
        shmWriteSidecarSlot(shm, COM_TAG_BP2_ONLINE,    bp2Online   ? 1.0 : 0.0, bp2Online   ? 1 : 0, bp2Online   ? "true" : "false", nowNs);
        shmWriteSidecarSlot(shm, COM_TAG_BP1_MIC_MUTED, bp1MicMuted ? 1.0 : 0.0, bp1MicMuted ? 1 : 0, bp1MicMuted ? "true" : "false", nowNs);
        shmWriteSidecarSlot(shm, COM_TAG_BP2_MIC_MUTED, bp2MicMuted ? 1.0 : 0.0, bp2MicMuted ? 1 : 0, bp2MicMuted ? "true" : "false", nowNs);
        shmWriteSidecarSlot(shm, COM_TAG_BP1_RX_MUTED,  bp1RxMuted  ? 1.0 : 0.0, bp1RxMuted  ? 1 : 0, bp1RxMuted  ? "true" : "false", nowNs);
        shmWriteSidecarSlot(shm, COM_TAG_BP2_RX_MUTED,  bp2RxMuted  ? 1.0 : 0.0, bp2RxMuted  ? 1 : 0, bp2RxMuted  ? "true" : "false", nowNs);
        shmWriteSidecarSlot(shm, COM_TAG_PTT_ACTIVE,    anyPtt      ? 1.0 : 0.0, anyPtt      ? 1 : 0, anyPtt      ? "true" : "false", nowNs);

        char[240] snapTxt = 0;
        for (int spin = 0; spin < 4; ++spin) {
            uint s1 = atomicLoad!(MemoryOrder.acq)(g_transcriptSeq);
            if ((s1 & 1u) != 0) continue;
            memcpy(snapTxt.ptr, g_lastTranscript.ptr, snapTxt.sizeof);
            uint s2 = atomicLoad!(MemoryOrder.acq)(g_transcriptSeq);
            if (s1 == s2) break;
        }
        double candVal = atomicLoad!(MemoryOrder.acq)(g_candidateVal);
        char[32] candStr = 0, hbStr = 0;
        snprintf(candStr.ptr, candStr.length, "%.4f", candVal);
        snprintf(hbStr.ptr,   hbStr.length,   "%lld", cast(long)comHeartbeat);

        shmWriteSidecarSlot(shm, COM_TAG_LAST_TRANSCRIPT, 0.0, 0, snapTxt.ptr, nowNs);
        shmWriteSidecarSlot(shm, COM_TAG_CANDIDATE_VALUE, candVal, cast(long)candVal, candStr.ptr, nowNs);
        shmWriteSidecarSlot(shm, COM_TAG_HEARTBEAT,       cast(double)comHeartbeat, comHeartbeat, hbStr.ptr, nowNs);
    }
}

private void detachShmMapping(ref MechShmLayout* shm, ref int shmFd, ref ino_t boundIno) @nogc nothrow {
    if (shm !is null) {
        munmap(shm, MECH_SHM_TOTAL_BYTES);
        shm = null;
    }
    if (shmFd >= 0) {
        close(shmFd);
        shmFd = -1;
    }
    boundIno = 0;
}

private bool syncShmAttachment(const(char)* shmPath, ref MechShmLayout* shm, ref int shmFd, ref ino_t boundIno) @nogc nothrow {
    if (shm !is null) {
        stat_t curSt;
        if (stat(shmPath, &curSt) != 0 ||
            curSt.st_ino != boundIno ||
            cast(size_t)curSt.st_size < MECH_SHM_TOTAL_BYTES ||
            shm.header.magic != MECH_SHM_MAGIC ||
            shm.header.version_ != SHM_GVL_VERSION) {
            detachShmMapping(shm, shmFd, boundIno);
        } else {
            return true;
        }
    }

    int fd = open(shmPath, O_RDWR);
    if (fd < 0) return false;

    stat_t st;
    if (fstat(fd, &st) != 0 || cast(size_t)st.st_size < MECH_SHM_TOTAL_BYTES) {
        close(fd);
        return false;
    }

    void* p = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (p is MAP_FAILED || p is null) {
        close(fd);
        return false;
    }

    auto cand = cast(MechShmLayout*)p;
    if (cand.header.magic != MECH_SHM_MAGIC || cand.header.version_ != SHM_GVL_VERSION) {
        munmap(p, MECH_SHM_TOTAL_BYTES);
        close(fd);
        return false;
    }

    shm = cand;
    shmFd = fd;
    boundIno = st.st_ino;
    return true;
}

private void runTelemetrySyncLoop() nothrow {
    MechShmLayout* shm = null;
    int shmFd = -1;
    ino_t boundIno = 0;
    int vkFd  = -1;

    uint[INTERCOM_MAX_PEERS] prevOnline  = 0;
    uint[INTERCOM_MAX_PEERS] prevNodeId  = 0;
    uint[INTERCOM_MAX_PEERS] prevChan    = 0;
    uint[INTERCOM_MAX_PEERS] prevMuted   = 0;
    uint[INTERCOM_MAX_PEERS] prevRxMuted = 0;
    long comHeartbeat = 0;
    char[4096] vkPipe = 0;

    const uint sleepUs = g_cfg.heartbeatIntervalMs * 1000u;

    while (atomicLoad!(MemoryOrder.acq)(g_running)) {
        // Lazy-attach & st_ino recreate check on /dev/shm/mech_gvl so mech-comd tolerates Mech-Studio restarts seamlessly
        syncShmAttachment(g_cfg.shmPath.ptr, shm, shmFd, boundIno);

        size_t vkLen = 0;
        syncComTagsOnce(shm, comHeartbeat, prevOnline, prevNodeId, prevChan, prevMuted, prevRxMuted, vkPipe, vkLen);

        if (g_cfg.valkeyEnabled && vkLen > 0) {
            if (vkFd < 0) {
                int fd = socket(AF_INET, SOCK_STREAM, 0);
                if (fd >= 0) {
                    int one = 1;
                    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, cast(socklen_t)one.sizeof);
                    timeval tv = timeval(0, 100_000);
                    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, cast(socklen_t)tv.sizeof);
                    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, cast(socklen_t)tv.sizeof);
                    sockaddr_in vAddr;
                    memset(&vAddr, 0, vAddr.sizeof);
                    vAddr.sin_family      = AF_INET;
                    vAddr.sin_port        = htons(g_cfg.valkeyPort);
                    vAddr.sin_addr.s_addr = htonl(g_cfg.valkeyIpHostOrder);
                    if (connect(fd, cast(sockaddr*)&vAddr, cast(socklen_t)vAddr.sizeof) == 0) {
                        vkFd = fd;
                    } else {
                        close(fd);
                    }
                }
            }
            if (vkFd >= 0) {
                if (send(vkFd, vkPipe.ptr, vkLen, 0) <= 0) {
                    close(vkFd);
                    vkFd = -1;
                } else {
                    ubyte[1024] drain = void;
                    recv(vkFd, drain.ptr, drain.length, 0);
                }
            }
        }

        usleep(sleepUs);
    }

    if (vkFd >= 0) close(vkFd);
    if (shm !is null) munmap(shm, MECH_SHM_TOTAL_BYTES);
    if (shmFd >= 0) close(shmFd);
}

// ============================================================================
// Deterministic Self-Test Suite (--selftest)
// ============================================================================
private double goertzelMag(const(float)* samples, size_t n, float freqHz, float fsHz) @nogc nothrow {
    enum float kTwoPi = 6.283185307f;
    float omega = kTwoPi * freqHz / fsHz;
    float coeff = 2.0f * cosf(omega);
    double s0 = 0.0, s1 = 0.0, s2 = 0.0;
    for (size_t i = 0; i < n; ++i) {
        s0 = cast(double)samples[i] + cast(double)coeff * s1 - s2;
        s2 = s1;
        s1 = s0;
    }
    double power = s1 * s1 + s2 * s2 - cast(double)coeff * s1 * s2;
    return power > 0.0 ? sqrtf(cast(float)power) / cast(double)n : 0.0;
}

private int runComSelfTest() nothrow {
    // 1. Verify /etc/mech/com.conf parser
    const(char)* tmpConf = "/tmp/mech_com_selftest_cfg.conf";
    FILE* fp = fopen(tmpConf, "w");
    if (fp is null) {
        fprintf(stderr, "[FAIL] Cannot create %s\n", tmpConf);
        return 1;
    }
    const(char)[] sampleCfg =
        "# Sample com.conf\n" ~
        "bind_addr = 10.78.0.1\n" ~
        "udp_port = 52010\n" ~
        "shm_path = /tmp/mech_gvl_test\n" ~
        "channel_groups = 4\n" ~
        "lease_timeout_ms = 1200\n" ~
        "beltpack_1_id = mech-mobile-01\n" ~
        "beltpack_2_id = mech-mobile-02\n";
    fwrite(sampleCfg.ptr, 1, sampleCfg.length, fp);
    fclose(fp);
    scope (exit) unlink(tmpConf);

    ComHubConfig parsed;
    parsed.initDefaults();
    if (!loadComConfigFile(tmpConf, parsed) ||
        parsed.bindIpHostOrder != 0x0A4E0001u ||
        parsed.udpPort != 52010 ||
        parsed.leaseTimeoutMs != 1200 ||
        parsed.beltpack1Id != 1 ||
        parsed.beltpack2Id != 2) {
        fprintf(stderr, "[FAIL] com.conf parser verification failed\n");
        return 1;
    }

    // 2. Verify @nogc nothrow 48 kHz Opus Jitter + Mix-Minus + Talk-Group Isolation
    int e1 = 0, d1 = 0, e2 = 0, d2 = 0;
    OpusEncoder* encA = opus_encoder_create(INTERCOM_SAMPLE_RATE, 1, OPUS_APPLICATION_VOIP, &e1);
    OpusEncoder* encB = opus_encoder_create(INTERCOM_SAMPLE_RATE, 1, OPUS_APPLICATION_VOIP, &e2);
    BeltpackPeer peerA, peerB, peerC;
    peerA.active = true; peerA.nodeId = 1; peerA.channelGroup = 1;
    peerB.active = true; peerB.nodeId = 2; peerB.channelGroup = 1;
    peerC.active = true; peerC.nodeId = 3; peerC.channelGroup = 2;
    peerA.dec = opus_decoder_create(INTERCOM_SAMPLE_RATE, 1, &d1);
    peerB.dec = opus_decoder_create(INTERCOM_SAMPLE_RATE, 1, &d2);
    if (encA is null || encB is null || peerA.dec is null || peerB.dec is null) {
        fprintf(stderr, "[FAIL] Opus codec allocation failed in selftest\n");
        return 1;
    }
    scope (exit) {
        opus_encoder_destroy(encA);
        opus_encoder_destroy(encB);
        opus_decoder_destroy(peerA.dec);
        opus_decoder_destroy(peerB.dec);
    }
    configureVoipOpusEncoder(encA);
    configureVoipOpusEncoder(encB);

    float[INTERCOM_PACKET_SAMPS] inA = void, inB = void;
    float[INTERCOM_PACKET_SAMPS] decA = void, decB = void;
    float[INTERCOM_PACKET_SAMPS] sumCh1 = void, sumCh2 = 0.0f;
    float[INTERCOM_PACKET_SAMPS] mixForA = void, mixForC = void;
    ubyte[INTERCOM_MAX_OPUS_BYTES] pktA = void, pktB = void;

    // Prime 4 frames (80 ms) of bin-centered 450 Hz (bin 9) on Peer A and 900 Hz (bin 18) on Peer B (CH 01)
    for (ushort seq = 0; seq < 4; ++seq) {
        for (size_t s = 0; s < INTERCOM_PACKET_SAMPS; ++s) {
            float t = cast(float)(seq * INTERCOM_PACKET_SAMPS + s) / 48_000.0f;
            inA[s] = 0.35f * sinf(6.283185307f * 450.0f * t);
            inB[s] = 0.35f * sinf(6.283185307f * 900.0f * t);
        }
        int la = opus_encode_float(encA, inA.ptr, INTERCOM_PACKET_SAMPS, pktA.ptr, INTERCOM_MAX_OPUS_BYTES);
        int lb = opus_encode_float(encB, inB.ptr, INTERCOM_PACKET_SAMPS, pktB.ptr, INTERCOM_MAX_OPUS_BYTES);
        peerA.pushPacket(seq, FLAG_PREFILTERED_DSP, pktA.ptr, cast(ushort)la);
        peerB.pushPacket(seq, FLAG_PREFILTERED_DSP, pktB.ptr, cast(ushort)lb);
        if (seq >= 1) {
            peerA.popAudio960(decA);
            peerB.popAudio960(decB);
        }
    }

    for (size_t s = 0; s < INTERCOM_PACKET_SAMPS; ++s) {
        sumCh1[s] = decA[s] + decB[s];
    }
    computePeerMixMinusFrame(sumCh1, decA, true, mixForA);
    computePeerMixMinusFrame(sumCh2, decA, false, mixForC);

    double self450 = goertzelMag(mixForA.ptr, INTERCOM_PACKET_SAMPS, 450.0f, 48_000.0f);
    double peer900 = goertzelMag(mixForA.ptr, INTERCOM_PACKET_SAMPS, 900.0f, 48_000.0f);
    ushort ch2Rms  = computeRmsQ15(mixForC.ptr, INTERCOM_PACKET_SAMPS);

    if (peer900 < 0.10 || self450 > 0.0005 || ch2Rms != 0) {
        fprintf(stderr, "[FAIL] Mix-Minus proof failed: peer900=%.5f self450=%.6f ch2Rms=%u\n", peer900, self450, ch2Rms);
        return 1;
    }

    // 3. Verify SHM v3 (1,637,632 B) COM.* tag updates, Dead-Man Heartbeat Lease & st_ino Recreate Re-attach
    auto shm = cast(MechShmLayout*)calloc(1, MechShmLayout.sizeof);
    if (shm is null) return 1;
    scope (exit) free(shm);

    shm.header.magic       = MECH_SHM_MAGIC;
    shm.header.version_    = SHM_GVL_VERSION;
    atomicStore!(MemoryOrder.rel)(shm.header.num_globals, cast(uint)COM_OWNED_TAGS.length);
    foreach (i, spec; COM_OWNED_TAGS) {
        shmCopyFixedStr(shm.globals[i].family, spec.family);
        shmCopyFixedStr(shm.globals[i].name,   spec.name);
        shm.globals[i].var_type = spec.varType;
        shm.globals[i].quality  = GVL_QUALITY_STALE;
    }

    g_cfg.initDefaults();
    atomicStore!(MemoryOrder.rel)(g_telem[0].online,  1u);
    atomicStore!(MemoryOrder.rel)(g_telem[0].nodeId,  1u);
    atomicStore!(MemoryOrder.rel)(g_telem[0].pttActive, 1u);
    publishTranscriptAndCandidate("set target to 71.25".ptr, 19, false, 0.0);

    long hb = 0;
    uint[INTERCOM_MAX_PEERS] pOnl = 0, pNid = 0, pCh = 0, pMut = 0, pRxM = 0;
    char[4096] vkBuf = 0;
    size_t vkLen = 0;
    syncComTagsOnce(shm, hb, pOnl, pNid, pCh, pMut, pRxM, vkBuf, vkLen, true);

    ulong checkNs = monoNs();
    if (!shmIsSidecarLeaseFresh(shm, COM_TAG_HEARTBEAT, checkNs, 1_000_000_000UL) ||
        shmIsSidecarLeaseFresh(shm, COM_TAG_HEARTBEAT, checkNs + 2_000_000_000UL, 1_000_000_000UL)) {
        fprintf(stderr, "[FAIL] SHM dead-man heartbeat lease check failed\n");
        return 1;
    }

    int cvSlot = shmFindSlotBySlice(shm, COM_TAG_CANDIDATE_VALUE);
    int bpSlot = shmFindSlotBySlice(shm, COM_TAG_BP1_ONLINE);
    if (cvSlot < 0 || bpSlot < 0 ||
        shmReadSlotBool(&shm.globals[bpSlot]) != 1 ||
        fabsf(cast(float)shmReadSlotFloat(&shm.globals[cvSlot]) - 71.25f) > 0.01f) {
        fprintf(stderr, "[FAIL] SHM COM.* slot verification failed\n");
        return 1;
    }

    // 4. Verify syncShmAttachment rejects undersized SHM and re-attaches across unlink + recreate (st_ino change)
    import core.sys.posix.fcntl : O_CREAT, O_TRUNC;
    const(char)* tmpShmPath = "/tmp/mech_com_selftest_shm_v3";
    unlink(tmpShmPath);
    scope (exit) unlink(tmpShmPath);

    int tfd = open(tmpShmPath, O_CREAT | O_TRUNC | O_RDWR, 0x1B0);
    if (tfd < 0) return 1;
    // Undersized (old v2 193,536 B) must be rejected cleanly
    if (ftruncate(tfd, 193_536) != 0) { close(tfd); return 1; }
    close(tfd);

    MechShmLayout* mappedShm = null;
    int mappedFd = -1;
    ino_t mappedIno = 0;
    scope (exit) detachShmMapping(mappedShm, mappedFd, mappedIno);

    if (syncShmAttachment(tmpShmPath, mappedShm, mappedFd, mappedIno)) {
        fprintf(stderr, "[FAIL] syncShmAttachment accepted undersized SHM file\n");
        return 1;
    }

    auto initShmFile = (const(char)* p, uint schemaGen) nothrow {
        int fd = open(p, O_CREAT | O_TRUNC | O_RDWR, 0x1B0);
        if (fd < 0) return false;
        if (ftruncate(fd, MECH_SHM_TOTAL_BYTES) != 0) { close(fd); return false; }
        void* mp = mmap(null, MECH_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (mp is MAP_FAILED || mp is null) { close(fd); return false; }
        auto lay = cast(MechShmLayout*)mp;
        lay.header.magic = MECH_SHM_MAGIC;
        lay.header.version_ = SHM_GVL_VERSION;
        atomicStore!(MemoryOrder.rel)(lay.header.schema_gen, schemaGen);
        munmap(mp, MECH_SHM_TOTAL_BYTES);
        close(fd);
        return true;
    };

    if (!initShmFile(tmpShmPath, 11u) || !syncShmAttachment(tmpShmPath, mappedShm, mappedFd, mappedIno)) {
        fprintf(stderr, "[FAIL] syncShmAttachment initial SHM v3 attach failed\n");
        return 1;
    }
    ino_t firstIno = mappedIno;
    if (atomicLoad!(MemoryOrder.acq)(mappedShm.header.schema_gen) != 11u) return 1;

    // Unlink and recreate a brand-new inode (create second file before unlink so inode strictly differs)
    const(char)* tmpShmPath2 = "/tmp/mech_com_selftest_shm_v3_next";
    unlink(tmpShmPath2);
    if (!initShmFile(tmpShmPath2, 42u)) return 1;
    import core.stdc.stdio : rename;
    if (rename(tmpShmPath2, tmpShmPath) != 0) { unlink(tmpShmPath2); return 1; }

    if (!syncShmAttachment(tmpShmPath, mappedShm, mappedFd, mappedIno) ||
        mappedIno == firstIno ||
        atomicLoad!(MemoryOrder.acq)(mappedShm.header.schema_gen) != 42u) {
        fprintf(stderr, "[FAIL] syncShmAttachment failed to detect st_ino recreate\n");
        return 1;
    }

    // 5. Verify UDP auto-discovery responder & optional BOB plugin socket tap (0x01 CREW vs 0x02 BOB)
    import core.sys.posix.sys.socket : getsockname;
    int hubFd = socket(AF_INET, SOCK_DGRAM, 0);
    int spkFd = socket(AF_INET, SOCK_DGRAM, 0);
    int bobFd = socket(AF_INET, SOCK_DGRAM, 0);
    if (hubFd < 0 || spkFd < 0 || bobFd < 0) {
        if (hubFd >= 0) close(hubFd);
        if (spkFd >= 0) close(spkFd);
        if (bobFd >= 0) close(bobFd);
        return 1;
    }
    scope (exit) { close(hubFd); close(spkFd); close(bobFd); }

    fcntl(hubFd, F_SETFL, fcntl(hubFd, F_GETFL, 0) | O_NONBLOCK);
    fcntl(spkFd, F_SETFL, fcntl(spkFd, F_GETFL, 0) | O_NONBLOCK);
    fcntl(bobFd, F_SETFL, fcntl(bobFd, F_GETFL, 0) | O_NONBLOCK);

    sockaddr_in hubLo, spkLo, bobLo;
    memset(&hubLo, 0, hubLo.sizeof);
    hubLo.sin_family = AF_INET;
    hubLo.sin_addr.s_addr = htonl(0x7F000001u);
    spkLo = hubLo;
    bobLo = hubLo;
    socklen_t sl = cast(socklen_t)sockaddr_in.sizeof;
    if (bind(hubFd, cast(const(sockaddr)*)&hubLo, sl) != 0 || getsockname(hubFd, cast(sockaddr*)&hubLo, &sl) != 0) return 1;
    if (bind(spkFd, cast(const(sockaddr)*)&spkLo, sl) != 0 || getsockname(spkFd, cast(sockaddr*)&spkLo, &sl) != 0) return 1;
    if (bind(bobFd, cast(const(sockaddr)*)&bobLo, sl) != 0 || getsockname(bobFd, cast(sockaddr*)&bobLo, &sl) != 0) return 1;

    BeltpackPeer[INTERCOM_MAX_PEERS] testPeers;
    ubyte[INTERCOM_MAX_UDP_PACKET] tRx = void, tTx = void;
    g_cfg.initDefaults(); // bobEnabled = false (unplugged default)

    // 5a. Send BOB tap packet while unplugged -> MUST be strict no-op (0 active peers, 0 packets forwarded)
    IntercomPacketHeader bobTestHdr;
    bobTestHdr.pkt_type    = PKT_AUDIO_OPUS;
    bobTestHdr.node_id     = 1;
    bobTestHdr.pkt_channel = PKT_CHANNEL_BOB_PLUGIN_TAP;
    bobTestHdr.payload_len = 4;
    ubyte[32] bobTestPkt = 0;
    memcpy(bobTestPkt.ptr, &bobTestHdr, IntercomPacketHeader.sizeof);
    sendto(spkFd, bobTestPkt.ptr, IntercomPacketHeader.sizeof + 4, 0, cast(const(sockaddr)*)&hubLo, sl);
    drainHubIncoming(hubFd, testPeers, tRx, tTx, 4, 3_000_000_000UL);
    if (testPeers[0].active) {
        fprintf(stderr, "[FAIL] Unplugged BOB channel 0x02 polluted crew peer slots!\n");
        return 1;
    }

    // 5b. Enable --bob-endpoint -> channel 0x02 packet forwards to bobFd; channel 0x01 heartbeat replies to spkFd
    g_cfg.bobEnabled     = true;
    g_cfg.bobIpHostOrder = 0x7F000001u;
    g_cfg.bobPort        = ntohs(bobLo.sin_port);
    sendto(spkFd, bobTestPkt.ptr, IntercomPacketHeader.sizeof + 4, 0, cast(const(sockaddr)*)&hubLo, sl);

    IntercomPacketHeader hbProbe;
    hbProbe.pkt_type    = PKT_HEARTBEAT;
    hbProbe.node_id     = 1;
    hbProbe.pkt_channel = PKT_CHANNEL_CREW_INTERCOM;
    hbProbe.payload_len = cast(ushort)IntercomHeartbeatPayload.sizeof;
    IntercomHeartbeatPayload hbIn;
    hbIn.origin_mono_us = 123_456UL;
    ubyte[64] hbPkt = 0;
    memcpy(hbPkt.ptr, &hbProbe, IntercomPacketHeader.sizeof);
    memcpy(hbPkt.ptr + IntercomPacketHeader.sizeof, &hbIn, IntercomHeartbeatPayload.sizeof);
    sendto(spkFd, hbPkt.ptr, IntercomPacketHeader.sizeof + IntercomHeartbeatPayload.sizeof, 0, cast(const(sockaddr)*)&hubLo, sl);

    drainHubIncoming(hubFd, testPeers, tRx, tTx, 4, 3_000_000_000UL);

    ubyte[64] bobGot = 0, spkGot = 0;
    ptrdiff_t bn = recvfrom(bobFd, bobGot.ptr, bobGot.length, 0, null, null);
    ptrdiff_t sn = recvfrom(spkFd, spkGot.ptr, spkGot.length, 0, null, null);
    if (bn != cast(ptrdiff_t)(IntercomPacketHeader.sizeof + 4) || sn != cast(ptrdiff_t)(IntercomPacketHeader.sizeof + IntercomHeartbeatPayload.sizeof)) {
        fprintf(stderr, "[FAIL] BOB tap / beacon reply failed (bn=%zd sn=%zd)\n", bn, sn);
        return 1;
    }
    IntercomPacketHeader spkReplyHdr = void;
    memcpy(&spkReplyHdr, spkGot.ptr, IntercomPacketHeader.sizeof);
    if (spkReplyHdr.node_id != HUB_NODE_ID || spkReplyHdr.pkt_channel != PKT_CHANNEL_CREW_INTERCOM) {
        fprintf(stderr, "[FAIL] Beacon reply header mismatch\n");
        return 1;
    }

    printf("[PASS] mech-comd v%s --selftest | com.conf=OK | Mix-Minus peer900Hz=%.4f self450Hz=%.6f ch2Rms=%u | BOB_tap=OK | SHM_v3=%zuB lease=OK st_ino=OK\n",
           MECH_COM_VERSION.ptr, peer900, self450, cast(uint)ch2Rms, MechShmLayout.sizeof);
    fflush(stdout);
    return 0;
}

int main(string[] args) {
    g_cfg.initDefaults();
    string confPath = DEFAULT_COM_CONF_PATH;

    for (size_t i = 1; i < args.length; ++i) {
        if (args[i] == "--version") {
            printf("mech-comd %s (Mech-ABI %s)\n", MECH_COM_VERSION.ptr, MECH_ABI_VERSION_STR.ptr);
            return 0;
        } else if (args[i] == "--selftest") {
            return runComSelfTest();
        } else if (args[i] == "--config" && i + 1 < args.length) {
            confPath = args[++i];
        }
    }

    loadComConfigFile(confPath.ptr, g_cfg);

    for (size_t i = 1; i < args.length; ++i) {
        string arg = args[i];
        if (arg == "--local-monitor") {
            g_cfg.localMonitor = true;
        } else if (arg == "--port" && i + 1 < args.length) {
            int p = parseSmallInt(args[++i]);
            if (p > 0 && p <= 65535) g_cfg.udpPort = cast(ushort)p;
        } else if (arg == "--bind" && i + 1 < args.length) {
            string b = args[++i];
            if (b == "0.0.0.0") {
                g_cfg.bindIpHostOrder = INADDR_ANY;
                shmCopyFixedStr(g_cfg.bindAddrStr, "0.0.0.0");
            } else {
                uint ip = 0;
                if (parseIpv4HostOrder(b, ip)) {
                    g_cfg.bindIpHostOrder = ip;
                    shmCopyFixedStr(g_cfg.bindAddrStr, b);
                }
            }
        } else if (arg == "--shm-path" && i + 1 < args.length) {
            shmCopyFixedStr(g_cfg.shmPath, args[++i]);
        } else if (arg == "--bob-endpoint" && i + 1 < args.length) {
            string bep = args[++i];
            if (bep.length == 0 || shmAsciiEqualsCI(bep, "disabled") || shmAsciiEqualsCI(bep, "off")) {
                g_cfg.bobEnabled = false;
                g_cfg.bobIpHostOrder = 0;
                g_cfg.bobPort = 0;
                shmCopyFixedStr(g_cfg.bobEndpointStr, "disabled");
            } else {
                uint bIp = 0;
                ushort bPort = 52099;
                if (parseEndpointIpPort(bep, bIp, bPort, 52099)) {
                    g_cfg.bobEnabled = true;
                    g_cfg.bobIpHostOrder = bIp;
                    g_cfg.bobPort = bPort;
                    shmCopyFixedStr(g_cfg.bobEndpointStr, bep);
                } else {
                    fprintf(stderr, "[MECH-COMD] FATAL: Invalid --bob-endpoint '%.*s' (expected <ipv4:port>)\n",
                            cast(int)bep.length, bep.ptr);
                    return 1;
                }
            }
        } else if (arg == "--config" && i + 1 < args.length) {
            ++i;
        }
    }

    signal(SIGINT,  &onSignal);
    signal(SIGTERM, &onSignal);
    signal(SIGPIPE, SIG_IGN);

    int sockFd = socket(AF_INET, SOCK_DGRAM, 0);
    if (sockFd < 0) {
        fprintf(stderr, "[MECH-COMD] FATAL: socket(AF_INET, SOCK_DGRAM) failed\n");
        return 1;
    }
    scope (exit) close(sockFd);

    int one = 1;
    setsockopt(sockFd, SOL_SOCKET, SO_REUSEADDR, &one, cast(socklen_t)one.sizeof);
    setsockopt(sockFd, SOL_SOCKET, SO_BROADCAST, &one, cast(socklen_t)one.sizeof);
    int bufBytes = 262_144;
    setsockopt(sockFd, SOL_SOCKET, SO_RCVBUF, &bufBytes, cast(socklen_t)bufBytes.sizeof);
    setsockopt(sockFd, SOL_SOCKET, SO_SNDBUF, &bufBytes, cast(socklen_t)bufBytes.sizeof);
    enum int IP_TOS = 1;
    int tosEf = 0xB8;
    setsockopt(sockFd, IPPROTO_IP, IP_TOS, &tosEf, cast(socklen_t)tosEf.sizeof);

    int fl = fcntl(sockFd, F_GETFL, 0);
    fcntl(sockFd, F_SETFL, fl | O_NONBLOCK);

    sockaddr_in bindAddr;
    memset(&bindAddr, 0, bindAddr.sizeof);
    bindAddr.sin_family      = AF_INET;
    bindAddr.sin_port        = htons(g_cfg.udpPort);
    bindAddr.sin_addr.s_addr = htonl(g_cfg.bindIpHostOrder);

    if (bind(sockFd, cast(const(sockaddr)*)&bindAddr, cast(socklen_t)bindAddr.sizeof) != 0) {
        fprintf(stderr, "[MECH-COMD] FATAL: bind(%s:%u) failed (errno=%d)\n",
                g_cfg.bindAddrStr.ptr, cast(uint)g_cfg.udpPort, errno);
        return 1;
    }

    BeltpackPeer[INTERCOM_MAX_PEERS] peers;
    for (size_t i = 0; i < INTERCOM_MAX_PEERS; ++i) {
        int errDec = 0, errEnc = 0;
        peers[i].nodeId       = 0;
        peers[i].channelGroup = 1;
        peers[i].dec = opus_decoder_create(INTERCOM_SAMPLE_RATE, 1, &errDec);
        peers[i].enc = opus_encoder_create(INTERCOM_SAMPLE_RATE, 1, OPUS_APPLICATION_VOIP, &errEnc);
        if (peers[i].dec is null || peers[i].enc is null || errDec != OPUS_OK || errEnc != OPUS_OK) {
            fprintf(stderr, "[MECH-COMD] FATAL: Opus codec init failed on slot %zu (dec=%d, enc=%d)\n", i, errDec, errEnc);
            return 1;
        }
        configureVoipOpusEncoder(peers[i].enc);
    }
    scope (exit) {
        for (size_t i = 0; i < INTERCOM_MAX_PEERS; ++i) {
            if (peers[i].dec !is null) opus_decoder_destroy(peers[i].dec);
            if (peers[i].enc !is null) opus_encoder_destroy(peers[i].enc);
        }
    }

    pa_simple* localPlay = null;
    if (g_cfg.localMonitor) {
        pa_sample_spec ss;
        ss.format   = PA_SAMPLE_FLOAT32LE;
        ss.rate     = INTERCOM_SAMPLE_RATE;
        ss.channels = 1;

        pa_buffer_attr ba;
        ba.maxlength = cast(uint)(INTERCOM_PACKET_SAMPS * float.sizeof * 4);
        ba.tlength   = cast(uint)(INTERCOM_PACKET_SAMPS * float.sizeof * 2);
        ba.prebuf    = cast(uint)(INTERCOM_PACKET_SAMPS * float.sizeof);
        ba.minreq    = uint.max;
        ba.fragsize  = uint.max;

        int paErr = 0;
        localPlay = pa_simple_new(
            null, "mech-comd", PA_STREAM_PLAYBACK, null,
            "Crew Mix Monitor", &ss, null, &ba, &paErr
        );
        if (localPlay !is null) {
            printf("[MECH-COMD] Local PipeWire/Pulse monitor ACTIVE (48 kHz FLOAT32LE mono)\n");
        } else {
            fprintf(stderr, "[MECH-COMD] WARN: local_monitor enabled, but pa_simple_new failed (%s)\n", pa_strerror(paErr));
        }
    }
    scope (exit) {
        if (localPlay !is null) pa_simple_free(localPlay);
    }

    printf("[MECH-COMD] v%s LIVE on %s:%u (SHM=%s, CH=1..%u, lease=%ums, bp1=%u, bp2=%u, bob_tap=%s)\n",
           MECH_COM_VERSION.ptr,
           g_cfg.bindAddrStr.ptr,
           cast(uint)g_cfg.udpPort,
           g_cfg.shmPath.ptr,
           cast(uint)g_cfg.channelGroups,
           g_cfg.leaseTimeoutMs,
           cast(uint)g_cfg.beltpack1Id,
           cast(uint)g_cfg.beltpack2Id,
           g_cfg.bobEndpointStr.ptr);
    fflush(stdout);

    auto telemThread = new Thread(&runTelemetrySyncLoop);
    telemThread.start();

    runAudioHubLoop(sockFd, peers, localPlay);

    atomicStore!(MemoryOrder.rel)(g_running, false);
    try { telemThread.join(false); } catch (Throwable) {}
    printf("[MECH-COMD] Shutting down cleanly.\n");
    fflush(stdout);
    return 0;
}
