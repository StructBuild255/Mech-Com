#include <hiredis/hiredis.h>
#include <pulse/pulseaudio.h>
#include <pulse/simple.h>
#include <pulse/error.h>
#include <fcntl.h>
#include <sys/mman.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cctype>
#include <cmath>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <map>
#include <mutex>
#include <set>
#include <sstream>
#include <string>
#include <thread>
#include <unistd.h>
#include <vector>

namespace fs = std::filesystem;

struct AparoidRnnoiseShm {
    int32_t vad_thr[8];
};

static std::atomic<bool> g_running{true};
static std::atomic<bool> g_slot_online{false};
static std::atomic<bool> g_slot_muted{false};
static std::mutex g_rms_mtx;
static std::string g_rms_source;

static void sig_handler(int) {
    g_running = false;
}

static std::string to_upper(std::string s) {
    std::transform(s.begin(), s.end(), s.begin(), [](unsigned char c) { return std::toupper(c); });
    return s;
}

static std::string trim(const std::string& s) {
    size_t b = s.find_first_not_of(" \t\r\n");
    if (b == std::string::npos) return "";
    size_t e = s.find_last_not_of(" \t\r\n");
    return s.substr(b, e - b + 1);
}

static std::string run_cmd(const std::string& cmd) {
    std::string out;
    FILE* fp = popen(cmd.c_str(), "r");
    if (!fp) return out;
    char buf[512];
    while (fgets(buf, sizeof(buf), fp)) {
        out += buf;
    }
    pclose(fp);
    return out;
}

static const std::string kUd100OuiPrefix = "00:01:95:";

static std::vector<std::string> parse_csv_macs_env(const char* env_name) {
    std::vector<std::string> out;
    const char* raw = std::getenv(env_name);
    if (!raw || !*raw) return out;
    std::istringstream iss(raw);
    std::string item;
    while (std::getline(iss, item, ',')) {
        std::string clean = to_upper(trim(item));
        if (!clean.empty()) out.push_back(clean);
    }
    return out;
}

static bool is_ignored_controller(const std::string& mac_up) {
    for (const auto& ign : parse_csv_macs_env("MECH_BT_IGNORED_MACS")) {
        if (mac_up == ign) return true;
    }
    return false;
}

static bool is_ud100_controller(const std::string& mac) {
    std::string m = to_upper(trim(mac));
    if (is_ignored_controller(m)) return false;
    return m.rfind(kUd100OuiPrefix, 0) == 0;
}

static std::map<std::string, std::string> enumerate_hci_adapters() {
    std::map<std::string, std::string> hci_to_mac;
    std::string hci_out = run_cmd("hciconfig -a 2>/dev/null");
    std::istringstream iss(hci_out);
    std::string line, cur_hci;
    while (std::getline(iss, line)) {
        if (line.rfind("hci", 0) == 0) {
            size_t colon = line.find(':');
            if (colon != std::string::npos) {
                cur_hci = trim(line.substr(0, colon));
            }
        } else if (!cur_hci.empty() && line.find("BD Address:") != std::string::npos) {
            size_t pos = line.find("BD Address:");
            std::istringstream ls(line.substr(pos + 11));
            std::string mac;
            if (ls >> mac) {
                mac = to_upper(trim(mac));
                if (is_ud100_controller(mac)) {
                    hci_to_mac[cur_hci] = mac;
                } else if (is_ignored_controller(mac)) {
                    run_cmd("sudo -n /usr/bin/hciconfig " + cur_hci + " down >/dev/null 2>&1 || true");
                }
            }
            cur_hci.clear();
        }
    }
    return hci_to_mac;
}

static bool is_device_paired(const std::string& hci, const std::string& mac_u) {
    if (hci.empty() || mac_u.empty()) return false;
    std::string out = run_cmd(
        "busctl get-property org.bluez /org/bluez/" + hci + "/dev_" + mac_u + " org.bluez.Device1 Paired 2>/dev/null"
    );
    return out.find("b true") != std::string::npos;
}

static bool is_device_connected(const std::string& hci, const std::string& mac_u) {
    if (hci.empty() || mac_u.empty()) return false;
    std::string out = run_cmd(
        "busctl --timeout=2 get-property org.bluez /org/bluez/" + hci + "/dev_" + mac_u + " org.bluez.Device1 Connected 2>/dev/null"
    );
    return out.find("b true") != std::string::npos;
}

// Fire-and-forget (never blocks the worker loop) short-timeout BlueZ D-Bus Device1 method call.
static void bluez_device_call_async(const std::string& hci, const std::string& mac_u, const std::string& method) {
    if (hci.empty() || hci == "UNPLUGGED" || mac_u.empty()) return;
    std::string cmd = "busctl --timeout=3 call org.bluez /org/bluez/" + hci + "/dev_" + mac_u +
                      " org.bluez.Device1 " + method + " >/dev/null 2>&1 &";
    std::system(cmd.c_str());
}

static std::string find_paired_controller_for_device(const std::string& target_mac, std::string* out_hci = nullptr) {
    if (target_mac.empty()) return "";
    std::string t_up = to_upper(target_mac);
    std::string t_u = t_up;
    std::replace(t_u.begin(), t_u.end(), ':', '_');
    std::string needle = "/dev_" + t_u;
    std::string tree_out = run_cmd("busctl tree org.bluez --list 2>/dev/null");
    std::istringstream iss(tree_out);
    std::string line;
    auto adapters = enumerate_hci_adapters();
    while (std::getline(iss, line)) {
        line = trim(line);
        if (line.find(needle) != std::string::npos && line.rfind("/org/bluez/hci", 0) == 0) {
            size_t s = 11; // strlen("/org/bluez/")
            size_t e = line.find('/', s);
            if (e != std::string::npos) {
                std::string hci = line.substr(s, e - s);
                auto it = adapters.find(hci);
                if (it != adapters.end() && is_ud100_controller(it->second) && is_device_paired(hci, t_u)) {
                    if (out_hci) *out_hci = hci;
                    return it->second;
                }
            }
        }
    }
    return "";
}

static void resolve_slot_adapter(
    int slot,
    const std::string& cfg_radio_mac,
    std::string& out_hci,
    std::string& out_hw_mac
) {
    auto adapters = enumerate_hci_adapters();
    std::string cfg_up = to_upper(cfg_radio_mac);

    if (is_ud100_controller(cfg_up)) {
        for (const auto& kv : adapters) {
            if (kv.second == cfg_up) {
                out_hci = kv.first;
                out_hw_mac = kv.second;
                return;
            }
        }
    }

    auto slot_macs = parse_csv_macs_env("MECH_BT_ADAPTER_MACS");
    if (slot >= 0 && static_cast<size_t>(slot) < slot_macs.size()) {
        const std::string& def_mac = slot_macs[slot];
        if (!def_mac.empty()) {
            for (const auto& kv : adapters) {
                if (kv.second == def_mac) {
                    out_hci = kv.first;
                    out_hw_mac = kv.second;
                    return;
                }
            }
        }
    }
    // Assign available UD100 USB adapters deterministically by sorted MAC order
    std::vector<std::pair<std::string, std::string>> sorted_ud100(adapters.begin(), adapters.end());
    std::sort(sorted_ud100.begin(), sorted_ud100.end(), [](const auto& a, const auto& b) {
        return a.second < b.second;
    });
    if (slot >= 0 && static_cast<size_t>(slot) < sorted_ud100.size()) {
        out_hci = sorted_ud100[slot].first;
        out_hw_mac = sorted_ud100[slot].second;
        return;
    }
    out_hci = "UNPLUGGED";
    out_hw_mac = "";
}

static std::map<std::string, std::string> hgetall_map(redisContext* rc, const std::string& key) {
    std::map<std::string, std::string> out;
    if (!rc) return out;
    redisReply* r = static_cast<redisReply*>(redisCommand(rc, "HGETALL %s", key.c_str()));
    if (!r) return out;
    if (r->type == REDIS_REPLY_ARRAY) {
        for (size_t i = 0; i + 1 < r->elements; i += 2) {
            std::string k = (r->element[i] && r->element[i]->str) ? r->element[i]->str : "";
            std::string v = (r->element[i + 1] && r->element[i + 1]->str) ? r->element[i + 1]->str : "";
            if (!k.empty()) out[k] = v;
        }
    }
    freeReplyObject(r);
    return out;
}

static void hset_str(redisContext* rc, const std::string& key, const std::string& field, const std::string& val) {
    if (!rc) return;
    redisReply* r = static_cast<redisReply*>(redisCommand(rc, "HSET %s %s %s", key.c_str(), field.c_str(), val.c_str()));
    if (r) freeReplyObject(r);
}

static void unload_module_id(int mod_id) {
    if (mod_id <= 0) return;
    run_cmd("pactl unload-module " + std::to_string(mod_id) + " >/dev/null 2>&1 || true");
}

static void cleanup_existing_slot_modules(int slot) {
    std::string mods_out = run_cmd("pactl list short modules 2>/dev/null");
    std::istringstream iss(mods_out);
    std::string line;
    std::string tag_ch = "rnnoise_ch_" + std::to_string(slot);
    std::string tag_sink_ch = "rnnoise_sink_ch_" + std::to_string(slot);
    std::string tag_in = "rnnoise_in_" + std::to_string(slot);
    std::string tag_out = "rnnoise_out_" + std::to_string(slot);
    std::vector<int> loopbacks, remaps, ladspas, nulls;
    while (std::getline(iss, line)) {
        if (line.find(tag_ch) != std::string::npos ||
            line.find(tag_sink_ch) != std::string::npos ||
            line.find(tag_in) != std::string::npos ||
            line.find(tag_out) != std::string::npos) {
            int id = std::atoi(line.c_str());
            if (id <= 0) continue;
            if (line.find("module-loopback") != std::string::npos) loopbacks.push_back(id);
            else if (line.find("module-remap-source") != std::string::npos) remaps.push_back(id);
            else if (line.find("module-ladspa-sink") != std::string::npos) ladspas.push_back(id);
            else nulls.push_back(id);
        }
    }
    std::ostringstream ucmd;
    for (int id : loopbacks) ucmd << "pactl unload-module " << id << " >/dev/null 2>&1 || true; ";
    for (int id : remaps)    ucmd << "pactl unload-module " << id << " >/dev/null 2>&1 || true; ";
    for (int id : ladspas)   ucmd << "pactl unload-module " << id << " >/dev/null 2>&1 || true; ";
    for (int id : nulls)     ucmd << "pactl unload-module " << id << " >/dev/null 2>&1 || true; ";
    std::string cmd_s = ucmd.str();
    if (!cmd_s.empty()) {
        run_cmd(cmd_s);
    }
}

// Find all PipeWire sink-input IDs currently feeding target_sink
static std::vector<int> find_sink_inputs_for_sink(const std::string& target_sink) {
    std::vector<int> result;
    if (target_sink.empty()) return result;
    std::string si_out = run_cmd("pactl list sink-inputs 2>/dev/null");
    std::istringstream iss(si_out);
    std::string line;
    int cur_id = -1;
    bool matched = false;
    std::string target_needle = "target.object = \"" + target_sink + "\"";
    while (std::getline(iss, line)) {
        std::string t = trim(line);
        if (t.rfind("Sink Input #", 0) == 0) {
            if (cur_id > 0 && matched) {
                result.push_back(cur_id);
            }
            cur_id = std::atoi(t.substr(12).c_str());
            matched = false;
        } else if (cur_id > 0 && t.find(target_needle) != std::string::npos) {
            matched = true;
        }
    }
    if (cur_id > 0 && matched) {
        result.push_back(cur_id);
    }
    return result;
}

// Map 0..150% UI volume <-> 0..15 Bluetooth HFP AT+VGS steps:
// step = clamp(round(vol_pct / 10.0), 0, 15) -> hw_sink_pct = round(step * 100.0 / 15.0)
static int vol_to_hw_step(int vol_pct) {
    return std::clamp(static_cast<int>(std::round(vol_pct / 10.0)), 0, 15);
}

static int hw_step_to_sink_pct(int step) {
    return std::clamp(static_cast<int>(std::round((step * 100.0) / 15.0)), 0, 100);
}

static int sink_pct_to_hw_step(int sink_pct) {
    return std::clamp(static_cast<int>(std::round((sink_pct * 15.0) / 100.0)), 0, 15);
}

// Persistent in-process libpulse client (<1ms sink volume poll & sink-input gain control, zero process forks)
class PulseVolClient {
public:
    pa_mainloop* ml = nullptr;
    pa_context* ctx = nullptr;

    ~PulseVolClient() {
        disconnect();
    }

    void disconnect() {
        if (ctx) {
            pa_context_disconnect(ctx);
            pa_context_unref(ctx);
            ctx = nullptr;
        }
        if (ml) {
            pa_mainloop_free(ml);
            ml = nullptr;
        }
    }

    bool ensure_connected() {
        if (ctx && pa_context_get_state(ctx) == PA_CONTEXT_READY) {
            int ret = 0;
            while (pa_mainloop_iterate(ml, 0, &ret) > 0) {}
            if (pa_context_get_state(ctx) == PA_CONTEXT_READY) return true;
        }
        disconnect();
        ml = pa_mainloop_new();
        if (!ml) return false;
        ctx = pa_context_new(pa_mainloop_get_api(ml), "aparoid_vol_ctrl");
        if (!ctx) {
            disconnect();
            return false;
        }
        if (pa_context_connect(ctx, nullptr, PA_CONTEXT_NOFLAGS, nullptr) < 0) {
            disconnect();
            return false;
        }
        auto t0 = std::chrono::steady_clock::now();
        while (true) {
            int ret = 0;
            pa_mainloop_iterate(ml, 1, &ret);
            pa_context_state_t st = pa_context_get_state(ctx);
            if (st == PA_CONTEXT_READY) return true;
            if (!PA_CONTEXT_IS_GOOD(st) ||
                std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - t0).count() > 400) {
                disconnect();
                return false;
            }
        }
    }

    int get_sink_volume_pct(const std::string& sink_name) {
        if (sink_name.empty() || !ensure_connected()) return -1;
        struct State {
            int pct = -1;
            bool done = false;
        } st;
        pa_operation* op = pa_context_get_sink_info_by_name(
            ctx,
            sink_name.c_str(),
            [](pa_context*, const pa_sink_info* i, int eol, void* userdata) {
                auto* s = static_cast<State*>(userdata);
                if (eol != 0 || !i) {
                    s->done = true;
                    return;
                }
                pa_volume_t v = pa_cvolume_avg(&i->volume);
                s->pct = std::clamp(
                    static_cast<int>(std::round((static_cast<double>(v) * 100.0) / static_cast<double>(PA_VOLUME_NORM))),
                    0,
                    150
                );
            },
            &st
        );
        if (!op) return -1;
        auto t0 = std::chrono::steady_clock::now();
        while (!st.done && pa_operation_get_state(op) == PA_OPERATION_RUNNING) {
            int ret = 0;
            pa_mainloop_iterate(ml, 1, &ret);
            if (std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - t0).count() > 150) {
                break;
            }
        }
        pa_operation_unref(op);
        return st.pct;
    }

    int set_gain(const std::string& bt_sink, int vol_pct, bool set_hw_sink) {
        if (bt_sink.empty() || !ensure_connected()) return 0;
        int clamped_vol = std::clamp(vol_pct, 0, 150);
        int hw_step = vol_to_hw_step(clamped_vol);
        int hw_sink_vol = hw_step_to_sink_pct(hw_step);

        if (set_hw_sink) {
            pa_cvolume cv;
            pa_cvolume_set(&cv, 1, static_cast<pa_volume_t>(std::round((hw_sink_vol / 100.0) * PA_VOLUME_NORM)));
            pa_operation* op_s = pa_context_set_sink_volume_by_name(ctx, bt_sink.c_str(), &cv, nullptr, nullptr);
            if (op_s) pa_operation_unref(op_s);
        }

        struct SiMatch {
            uint32_t index;
            uint8_t channels;
        };
        struct ListState {
            std::string target;
            std::vector<SiMatch> matches;
            bool done = false;
        } lst;
        lst.target = bt_sink;

        pa_operation* op_l = pa_context_get_sink_input_info_list(
            ctx,
            [](pa_context*, const pa_sink_input_info* i, int eol, void* userdata) {
                auto* s = static_cast<ListState*>(userdata);
                if (eol != 0 || !i) {
                    s->done = true;
                    return;
                }
                const char* tobj = i->proplist ? pa_proplist_gets(i->proplist, "target.object") : nullptr;
                if (tobj && s->target == tobj) {
                    uint8_t ch = (i->volume.channels > 0) ? i->volume.channels : 1;
                    s->matches.push_back({i->index, ch});
                }
            },
            &lst
        );
        if (op_l) {
            auto t0 = std::chrono::steady_clock::now();
            while (!lst.done && pa_operation_get_state(op_l) == PA_OPERATION_RUNNING) {
                int ret = 0;
                pa_mainloop_iterate(ml, 1, &ret);
                if (std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - t0).count() > 150) {
                    break;
                }
            }
            pa_operation_unref(op_l);
        }

        pa_volume_t si_v = static_cast<pa_volume_t>(std::round((clamped_vol / 100.0) * PA_VOLUME_NORM));
        std::vector<pa_operation*> ops;
        for (const auto& m : lst.matches) {
            pa_operation* op_m = pa_context_set_sink_input_mute(ctx, m.index, 0, nullptr, nullptr);
            if (op_m) ops.push_back(op_m);
            pa_cvolume cv;
            pa_cvolume_set(&cv, m.channels, si_v);
            pa_operation* op_v = pa_context_set_sink_input_volume(ctx, m.index, &cv, nullptr, nullptr);
            if (op_v) ops.push_back(op_v);
        }
        auto t1 = std::chrono::steady_clock::now();
        while (!ops.empty()) {
            bool any_running = false;
            for (auto* o : ops) {
                if (pa_operation_get_state(o) == PA_OPERATION_RUNNING) {
                    any_running = true;
                    break;
                }
            }
            if (!any_running) break;
            int ret = 0;
            pa_mainloop_iterate(ml, 1, &ret);
            if (std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - t1).count() > 100) {
                break;
            }
        }
        for (auto* o : ops) {
            pa_operation_unref(o);
        }
        return static_cast<int>(lst.matches.size());
    }
};

// Apply 0..150% software PCM gain to module-loopback sink-inputs, RNNoise source, raw mic source, and 15-step hardware sink
static std::vector<int> apply_channel_audio_gain(
    const std::string& bt_sink,
    const std::string& raw_mic_src,
    const std::string& rnn_remap,
    int vol_pct,
    bool set_hw_sink
) {
    int clamped_vol = std::clamp(vol_pct, 0, 150);
    int hw_step = vol_to_hw_step(clamped_vol);
    int hw_sink_vol = hw_step_to_sink_pct(hw_step);
    std::vector<int> si_ids = find_sink_inputs_for_sink(bt_sink);

    std::ostringstream cmd;
    if (!bt_sink.empty()) {
        cmd << "pactl suspend-sink " << bt_sink << " 0 >/dev/null 2>&1 || true; ";
        cmd << "pactl set-sink-mute " << bt_sink << " 0 >/dev/null 2>&1 || true; ";
        if (set_hw_sink) {
            cmd << "pactl set-sink-volume " << bt_sink << " " << hw_sink_vol << "% >/dev/null 2>&1 || true; ";
        }
    }
    for (int id : si_ids) {
        cmd << "pactl set-sink-input-mute " << id << " 0 >/dev/null 2>&1 || true; ";
        cmd << "pactl set-sink-input-volume " << id << " " << clamped_vol << "% >/dev/null 2>&1 || true; ";
    }
    if (!raw_mic_src.empty()) {
        cmd << "pactl set-source-volume " << raw_mic_src << " 100% >/dev/null 2>&1 || true; ";
    }
    if (!rnn_remap.empty()) {
        cmd << "pactl set-source-volume " << rnn_remap << " 120% >/dev/null 2>&1 || true; ";
    }
    run_cmd(cmd.str());
    return si_ids;
}

// Per-Channel Live Mic RMS Meter (100ms cadence directly from bluez_input.<MAC>.* at native 8kHz mono)
static void slot_rms_monitor_loop(int slot) {
    std::string ch_key = "aparoid:ch:" + std::to_string(slot);
    std::string app_name = "aparoid_ch" + std::to_string(slot) + "_rms";
    std::string stream_name = "Ch" + std::to_string(slot) + "_Mic_RMS_Meter";

    redisContext* r_rms = nullptr;
    auto ensure_rms_redis = [&]() -> bool {
        if (r_rms && !r_rms->err) return true;
        if (r_rms) redisFree(r_rms);
        r_rms = redisConnect("127.0.0.1", 6379);
        if (!r_rms || r_rms->err) return false;
        struct timeval tv = {1, 500000};
        redisSetTimeout(r_rms, tv);
        return true;
    };

    pa_sample_spec ss;
    ss.format = PA_SAMPLE_S16LE;
    ss.rate = 16000;
    ss.channels = 1;

    pa_buffer_attr ba;
    std::memset(&ba, 0xFF, sizeof(ba));
    ba.fragsize = 640;   // 20ms quantum at 16kHz mSBC s16le (matches SCO latency_msec=25)
    ba.maxlength = 6400; // 200ms ringbuffer

    pa_simple* pa_rec = nullptr;
    std::string opened_src;
    std::vector<int16_t> samples(1600, 0); // 100ms RMS window per read at 16kHz
    int last_written_pct = -1;

    while (g_running) {
        std::string want_src;
        {
            std::lock_guard<std::mutex> lk(g_rms_mtx);
            want_src = g_rms_source;
        }
        if (!g_slot_online.load() || g_slot_muted.load() || want_src.empty()) {
            if (pa_rec) {
                pa_simple_free(pa_rec);
                pa_rec = nullptr;
                opened_src.clear();
            }
            if (last_written_pct != 0 && ensure_rms_redis()) {
                hset_str(r_rms, ch_key, "mic_level", "0");
                if (slot == 0) {
                    hset_str(r_rms, "aparoid:master", "mic_level", "0");
                    std::ofstream mf("/tmp/aparoid_mic_level");
                    if (mf.is_open()) mf << "0\n\n";
                }
                last_written_pct = 0;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(120));
            continue;
        }

        if (pa_rec && opened_src != want_src) {
            pa_simple_free(pa_rec);
            pa_rec = nullptr;
            opened_src.clear();
        }

        if (!pa_rec) {
            int err = 0;
            pa_rec = pa_simple_new(
                nullptr,
                app_name.c_str(),
                PA_STREAM_RECORD,
                want_src.c_str(),
                stream_name.c_str(),
                &ss,
                nullptr,
                &ba,
                &err
            );
            if (!pa_rec) {
                std::this_thread::sleep_for(std::chrono::milliseconds(250));
                continue;
            }
            opened_src = want_src;
        }

        int err = 0;
        if (pa_simple_read(pa_rec, samples.data(), samples.size() * sizeof(int16_t), &err) < 0) {
            pa_simple_free(pa_rec);
            pa_rec = nullptr;
            opened_src.clear();
            std::this_thread::sleep_for(std::chrono::milliseconds(150));
            continue;
        }

        double sum_sq = 0.0;
        for (int16_t s : samples) {
            double v = static_cast<double>(s);
            sum_sq += v * v;
        }
        double rms = std::sqrt(sum_sq / static_cast<double>(samples.size()));
        double adj_rms = std::max(0.0, rms - 3.5);
        int pct = std::clamp(static_cast<int>(std::round(std::sqrt(adj_rms / 2200.0) * 100.0)), 0, 100);
        if (pct < 2) pct = 0;

        if (ensure_rms_redis()) {
            hset_str(r_rms, ch_key, "mic_level", std::to_string(pct));
            if (slot == 0) {
                hset_str(r_rms, "aparoid:master", "mic_level", std::to_string(pct));
                std::ofstream mf("/tmp/aparoid_mic_level");
                if (mf.is_open()) {
                    mf << pct << "\n\n";
                }
            }
            last_written_pct = pct;
        }
    }

    if (pa_rec) {
        pa_simple_free(pa_rec);
    }
    if (r_rms) {
        redisFree(r_rms);
    }
}

int main(int argc, char** argv) {
    if (argc < 2) {
        std::cerr << "Usage: aparoid_ch_worker <slot 0..3>\n";
        return 1;
    }
    int slot = std::atoi(argv[1]);
    if (slot < 0 || slot > 3) {
        cleanup_existing_slot_modules(slot);
        return 0;
    }

    std::signal(SIGINT, sig_handler);
    std::signal(SIGTERM, sig_handler);

    std::string ch_key = "aparoid:ch:" + std::to_string(slot);
    std::string rnn_null = "rnnoise_out_" + std::to_string(slot);
    std::string rnn_ladspa = "rnnoise_sink_ch_" + std::to_string(slot);
    std::string rnn_remap = "rnnoise_ch_" + std::to_string(slot);

    redisContext* rc = nullptr;
    auto ensure_redis = [&]() -> bool {
        if (rc && !rc->err) return true;
        if (rc) redisFree(rc);
        rc = redisConnect("127.0.0.1", 6379);
        if (!rc || rc->err) {
            return false;
        }
        struct timeval tv = {1, 500000};
        redisSetTimeout(rc, tv);
        return true;
    };

    int mod_null_id = 0;
    int mod_ladspa_id = 0;
    int mod_feed_id = 0;
    int mod_remap_id = 0;

    auto teardown_all_modules = [&]() {
        unload_module_id(mod_remap_id);  mod_remap_id = 0;
        unload_module_id(mod_feed_id);   mod_feed_id = 0;
        unload_module_id(mod_ladspa_id); mod_ladspa_id = 0;
        unload_module_id(mod_null_id);   mod_null_id = 0;
        cleanup_existing_slot_modules(slot);
    };

    std::thread rms_thread(slot_rms_monitor_loop, slot);

    std::string last_target_mac;
    std::string last_cfg_radio_mac;
    std::string last_active_sink;
    std::string cached_hci_dev;
    std::string cached_hw_radio_mac;
    std::string cached_paired_ctrl_mac;
    std::string cached_paired_hci;
    bool was_holding = false;
    int last_applied_vol = -1;
    int last_applied_mute = -1;
    int prev_hw_step = -1;
    int last_si_count = -1;
    int consec_connect_fails = 0;
    auto last_bt_attempt = std::chrono::steady_clock::now() - std::chrono::seconds(20);
    auto last_ui_vol_set = std::chrono::steady_clock::now() - std::chrono::seconds(10);
    auto last_topo_check = std::chrono::steady_clock::now() - std::chrono::seconds(10);

    std::string cached_bt_sink;
    std::string cached_raw_mic_src;
    std::string cached_matched_mac_u;
    std::string cached_codec_profile = "16kHz Wideband (mSBC)";
    std::string tried_msbc_upgrade_mac;
    std::string verified_paired_mac_u;
    PulseVolClient pulse_vol;

    AparoidRnnoiseShm* rnnoise_shm = nullptr;
    int rnnoise_shm_fd = shm_open("/aparoid_rnnoise_ctrl", O_CREAT | O_RDWR, 0666);
    if (rnnoise_shm_fd >= 0) {
        if (ftruncate(rnnoise_shm_fd, sizeof(AparoidRnnoiseShm)) == 0) {
            void* p = mmap(nullptr, sizeof(AparoidRnnoiseShm), PROT_READ | PROT_WRITE, MAP_SHARED, rnnoise_shm_fd, 0);
            if (p != MAP_FAILED) {
                rnnoise_shm = static_cast<AparoidRnnoiseShm*>(p);
            }
        }
    }

    while (g_running) {
        if (!ensure_redis()) {
            std::this_thread::sleep_for(std::chrono::milliseconds(400));
            continue;
        }

        hset_str(rc, ch_key, "worker_pid", std::to_string(getpid()));
        {
            // 250 ms liveness heartbeat consumed by the hal.py supervisor (never starved: no blocking calls below)
            long long hb_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                std::chrono::system_clock::now().time_since_epoch()).count();
            redisReply* r_hb = static_cast<redisReply*>(redisCommand(
                rc, "SET aparoid:ch:%d:hb %lld EX 5", slot, hb_ms));
            if (r_hb) freeReplyObject(r_hb);
        }

        {
            redisReply* r_scan = static_cast<redisReply*>(redisCommand(rc, "GET aparoid:scan:active"));
            bool scan_active = (r_scan && r_scan->type == REDIS_REPLY_STRING && r_scan->str && std::string(r_scan->str) == "1");
            if (r_scan) freeReplyObject(r_scan);
            if (scan_active) {
                // hal.py owns the radios while a D-Bus auto-pair is running: stay idle, keep heart-beating.
                std::this_thread::sleep_for(std::chrono::milliseconds(250));
                continue;
            }
        }

        auto ch_map = hgetall_map(rc, ch_key);
        std::string cfg_radio_mac = to_upper(trim(ch_map["radio_mac"]));
        std::string target_mac    = to_upper(trim(ch_map["target_mac"]));
        bool hold                 = (ch_map.find("hold") == ch_map.end() || ch_map["hold"] == "1");
        bool muted                = (ch_map["muted"] == "1");
        bool use_rnnoise          = (ch_map.find("rnnoise") == ch_map.end() || ch_map["rnnoise"] == "1");
        int vol_pct               = std::clamp(std::atoi(ch_map["volume"].empty() ? "100" : ch_map["volume"].c_str()), 0, 150);
        int vad_threshold         = std::clamp(std::atoi(ch_map["rnnoise_threshold"].empty() ? "50" : ch_map["rnnoise_threshold"].c_str()), 0, 100);
        double vol_ts             = std::atof(ch_map["vol_ts"].empty() ? "0" : ch_map["vol_ts"].c_str());

        if (rnnoise_shm) {
            __atomic_store_n(&rnnoise_shm->vad_thr[slot], 1000 + vad_threshold, __ATOMIC_RELAXED);
        }

        g_slot_muted.store(muted);

        if (cfg_radio_mac != last_cfg_radio_mac || cached_hci_dev.empty()) {
            last_cfg_radio_mac = cfg_radio_mac;
            resolve_slot_adapter(slot, cfg_radio_mac, cached_hci_dev, cached_hw_radio_mac);
            if (!cached_hci_dev.empty()) {
                hset_str(rc, ch_key, "hci_dev", cached_hci_dev);
                hset_str(rc, ch_key, "hw_radio_mac", cached_hw_radio_mac);
            }
        }

        if (target_mac != last_target_mac) {
            if (!last_target_mac.empty()) {
                g_slot_online.store(false);
                teardown_all_modules();
            }
            last_target_mac = target_mac;
            cached_paired_hci.clear();
            cached_paired_ctrl_mac = find_paired_controller_for_device(target_mac, &cached_paired_hci);
            if (!cached_paired_hci.empty() && !cached_paired_ctrl_mac.empty()) {
                hset_str(rc, ch_key, "hci_dev", cached_paired_hci);
                hset_str(rc, ch_key, "hw_radio_mac", cached_paired_ctrl_mac);
            }
            last_active_sink.clear();
            cached_bt_sink.clear();
            cached_raw_mic_src.clear();
            cached_matched_mac_u.clear();
            tried_msbc_upgrade_mac.clear();
            last_applied_vol = -1;
            prev_hw_step = -1;
            last_si_count = -1;
        }

        if (target_mac.empty() || target_mac == "UNASSIGNED") {
            g_slot_online.store(false);
            if (mod_null_id || mod_ladspa_id || mod_feed_id || mod_remap_id) {
                teardown_all_modules();
            }
            hset_str(rc, ch_key, "online", "0");
            hset_str(rc, ch_key, "connecting", "0");
            hset_str(rc, ch_key, "mic_level", "0");
            hset_str(rc, ch_key, "sink_name", "");
            hset_str(rc, ch_key, "active_sink", "");
            hset_str(rc, ch_key, "active_source", "");
            hset_str(rc, ch_key, "raw_source", "");
            hset_str(rc, ch_key, "codec_profile", "Standby");
            std::this_thread::sleep_for(std::chrono::milliseconds(250));
            continue;
        }

        if (!hold) {
            g_slot_online.store(false);
            if (mod_null_id || mod_ladspa_id || mod_feed_id || mod_remap_id) {
                teardown_all_modules();
            }
            if (was_holding && !target_mac.empty()) {
                std::string d_hci = !cached_paired_hci.empty() ? cached_paired_hci : cached_hci_dev;
                std::string d_mac_u = target_mac;
                std::replace(d_mac_u.begin(), d_mac_u.end(), ':', '_');
                bluez_device_call_async(d_hci, d_mac_u, "Disconnect");
            }
            was_holding = false;
            hset_str(rc, ch_key, "online", "0");
            hset_str(rc, ch_key, "connecting", "0");
            hset_str(rc, ch_key, "mic_level", "0");
            hset_str(rc, ch_key, "sink_name", "");
            hset_str(rc, ch_key, "active_sink", "");
            hset_str(rc, ch_key, "active_source", "");
            hset_str(rc, ch_key, "raw_source", "");
            hset_str(rc, ch_key, "codec_profile", "Standby");
            std::this_thread::sleep_for(std::chrono::milliseconds(250));
            continue;
        }
        was_holding = true;

        auto now_tp = std::chrono::steady_clock::now();
        long elapsed_topo_ms = std::chrono::duration_cast<std::chrono::milliseconds>(now_tp - last_topo_check).count();
        bool need_topo_check = ((cached_bt_sink.empty() || cached_raw_mic_src.empty()) && elapsed_topo_ms >= 2000) ||
                               (elapsed_topo_ms >= 20000);

        if (need_topo_check) {
            last_topo_check = now_tp;
            std::string target_mac_u = target_mac;
            std::replace(target_mac_u.begin(), target_mac_u.end(), ':', '_');

            std::string pw_out = run_cmd(
                "pactl list short cards 2>/dev/null; echo '===SRC==='; "
                "pactl list short sources 2>/dev/null; echo '===SNK==='; "
                "pactl list short sinks 2>/dev/null; echo '===MOD==='; "
                "pactl list short modules 2>/dev/null"
            );

            size_t p_src = pw_out.find("===SRC===");
            size_t p_snk = pw_out.find("===SNK===");
            size_t p_mod = pw_out.find("===MOD===");
            std::string sec_cards = (p_src != std::string::npos) ? pw_out.substr(0, p_src) : pw_out;
            std::string sec_srcs  = (p_src != std::string::npos && p_snk != std::string::npos) ? pw_out.substr(p_src + 9, p_snk - (p_src + 9)) : "";
            std::string sec_snks  = (p_snk != std::string::npos && p_mod != std::string::npos) ? pw_out.substr(p_snk + 9, p_mod - (p_snk + 9)) : "";
            std::string sec_mods  = (p_mod != std::string::npos) ? pw_out.substr(p_mod + 9) : "";

            std::string matched_mac_u;
            if (sec_cards.find("bluez_card." + target_mac_u) != std::string::npos) {
                matched_mac_u = target_mac_u;
            }

            if (matched_mac_u.empty()) {
                g_slot_online.store(false);
                if (mod_null_id || mod_ladspa_id || mod_feed_id || mod_remap_id) {
                    teardown_all_modules();
                }
                cached_bt_sink.clear();
                cached_raw_mic_src.clear();
                cached_matched_mac_u.clear();
                tried_msbc_upgrade_mac.clear();
                last_applied_vol = -1;
                prev_hw_step = -1;
                last_si_count = -1;
                hset_str(rc, ch_key, "online", "0");
                hset_str(rc, ch_key, "mic_level", "0");
                hset_str(rc, ch_key, "sink_name", "");
                hset_str(rc, ch_key, "active_sink", "");
                hset_str(rc, ch_key, "active_source", "");
                hset_str(rc, ch_key, "raw_source", "");
                hset_str(rc, ch_key, "codec_profile", "Standby");

                verified_paired_mac_u.clear();
                if (std::chrono::duration_cast<std::chrono::seconds>(now_tp - last_bt_attempt).count() >= 6) {
                    last_bt_attempt = now_tp;
                    cached_paired_ctrl_mac = find_paired_controller_for_device(target_mac, &cached_paired_hci);
                    std::string use_hci = !cached_paired_hci.empty() ? cached_paired_hci : cached_hci_dev;
                    bool paired = is_device_paired(use_hci, target_mac_u);
                    if (paired && !is_device_connected(use_hci, target_mac_u)) {
                        // Walk-away auto-reconnect for an already-bonded headset (never Pair/Remove here).
                        hset_str(rc, ch_key, "connecting", "1");
                        hset_str(rc, ch_key, "bond_state", "PAIRED");
                        bluez_device_call_async(use_hci, target_mac_u, "Connect");
                    } else if (!paired) {
                        // Not bonded on this radio: pairing is owned exclusively by hal.py autopair_slot().
                        hset_str(rc, ch_key, "connecting", "0");
                        hset_str(rc, ch_key, "bond_state", "UNPAIRED");
                    }
                }
                std::this_thread::sleep_for(std::chrono::milliseconds(250));
                continue;
            }

            consec_connect_fails = 0;
            if (verified_paired_mac_u != matched_mac_u) {
                verified_paired_mac_u = matched_mac_u;
                hset_str(rc, ch_key, "bond_state", "PAIRED");
            }
            std::string card_name = "bluez_card." + matched_mac_u;
            std::string raw_mic_src;
            std::string raw_mic_line;
            std::string bt_sink;

            {
                std::istringstream siss(sec_srcs);
                std::string ln;
                while (std::getline(siss, ln)) {
                    if (ln.find(".monitor") != std::string::npos) continue;
                    if (ln.find("bluez_input." + matched_mac_u) != std::string::npos ||
                        ln.find("bluez_source." + matched_mac_u) != std::string::npos) {
                        std::istringstream ls(ln);
                        std::string id_s, name_s;
                        ls >> id_s >> name_s;
                        if (!name_s.empty()) {
                            raw_mic_src = name_s;
                            raw_mic_line = ln;
                            break;
                        }
                    }
                }
            }
            {
                std::istringstream kiss(sec_snks);
                std::string ln;
                while (std::getline(kiss, ln)) {
                    if (ln.find("bluez_output." + matched_mac_u) != std::string::npos ||
                        ln.find("bluez_sink." + matched_mac_u) != std::string::npos) {
                        std::istringstream ls(ln);
                        std::string id_s, name_s;
                        ls >> id_s >> name_s;
                        if (!name_s.empty()) {
                            bt_sink = name_s;
                            break;
                        }
                    }
                }
            }

            if (raw_mic_src.empty() || bt_sink.empty()) {
                // Negotiate 16kHz Wideband HFP (mSBC: headset-head-unit) first, falling back to 8kHz CVSD only if mSBC is unavailable
                run_cmd("pactl set-card-profile " + card_name + " headset-head-unit >/dev/null 2>&1 || "
                        "pactl set-card-profile " + card_name + " headset-head-unit-msbc >/dev/null 2>&1 || "
                        "pactl set-card-profile " + card_name + " headset-head-unit-cvsd >/dev/null 2>&1 || true");
                tried_msbc_upgrade_mac = matched_mac_u;
                std::this_thread::sleep_for(std::chrono::milliseconds(300));
                continue;
            }

            if (raw_mic_line.find("8000Hz") != std::string::npos && tried_msbc_upgrade_mac != matched_mac_u) {
                // Upgrade already-connected 8kHz CVSD headset to 16kHz Wideband HFP (mSBC)
                tried_msbc_upgrade_mac = matched_mac_u;
                run_cmd("pactl set-card-profile " + card_name + " headset-head-unit >/dev/null 2>&1 || "
                        "pactl set-card-profile " + card_name + " headset-head-unit-msbc >/dev/null 2>&1 || true");
                std::this_thread::sleep_for(std::chrono::milliseconds(300));
                last_topo_check = now_tp - std::chrono::seconds(30);
                continue;
            }

            bool is_msbc_16k = (raw_mic_line.find("16000Hz") != std::string::npos || raw_mic_line.find("8000Hz") == std::string::npos);
            cached_codec_profile = is_msbc_16k ? "16kHz Wideband (mSBC)" : "8kHz Narrowband (CVSD)";
            cached_bt_sink = bt_sink;
            cached_raw_mic_src = raw_mic_src;
            cached_matched_mac_u = matched_mac_u;

            // Verify Stage A: bluez_input.<MAC> -> (latency_msec=25, mono) -> rnnoise_sink_ch_<slot> (Pre-EQ -> DeepFilterNet -> Presence EQ) -> rnnoise_out_<slot> -> rnnoise_ch_<slot>
            bool has_null = (sec_snks.find(rnn_null) != std::string::npos);
            bool has_ladspa = (sec_snks.find(rnn_ladspa) != std::string::npos);
            bool has_remap = (sec_srcs.find(rnn_remap) != std::string::npos);
            bool has_feed = false;
            bool has_aparoid_plugin = false;
            {
                std::istringstream miss(sec_mods);
                std::string mln;
                while (std::getline(miss, mln)) {
                    if (mln.find("module-loopback") != std::string::npos &&
                        mln.find("sink=" + rnn_ladspa) != std::string::npos &&
                        mln.find("source=" + raw_mic_src) != std::string::npos &&
                        mln.find("channels=1") != std::string::npos) {
                        has_feed = true;
                    }
                    if (mln.find("module-ladspa-sink") != std::string::npos &&
                        mln.find("sink_name=" + rnn_ladspa) != std::string::npos &&
                        mln.find("channels=1") != std::string::npos &&
                        mln.find("libdeep_filter_ladspa.so") != std::string::npos &&
                        mln.find("label=deep_filter_mono") != std::string::npos) {
                        has_aparoid_plugin = true;
                    }
                }
            }

            if (!(has_null && has_ladspa && has_remap && has_feed && has_aparoid_plugin)) {
                cleanup_existing_slot_modules(slot);

                // Write Multi-Stage PipeWire Filter-Chain configuration (Pre-EQ bq_highpass 110Hz -> DeepFilterNet deep_filter_mono -> Broadcast Presence EQ)
                {
                    std::ofstream fconf("/tmp/aparoid_filter_ch_" + std::to_string(slot) + ".conf");
                    if (fconf.is_open()) {
                        fconf << "# APAROID Multi-Stage PipeWire Filter-Chain (CH" << slot << ")\n"
                              << "# Stage 1: bq_highpass (110 Hz, Q=0.707) -> Stage 2: DeepFilterNet (deep_filter_mono) -> Stage 3: Broadcast Voice Shaper\n"
                              << "context.modules = [\n"
                              << "  {\n"
                              << "    name = libpipewire-module-filter-chain\n"
                              << "    args = {\n"
                              << "      node.description = \"Aparoid DeepFilterNet + Broadcast EQ CH" << slot << "\"\n"
                              << "      media.name       = \"Aparoid DeepFilterNet + Broadcast EQ CH" << slot << "\"\n"
                              << "      filter.graph = {\n"
                              << "        nodes = [\n"
                              << "          { type = builtin name = hp110   label = bq_highpass control = { \"Freq\" = 110.0 \"Q\" = 0.707 } }\n"
                              << "          { type = ladspa  name = dfnet   plugin = \"/usr/lib/mech/libdeep_filter_ladspa.so\" label = deep_filter_mono control = { \"Attenuation Limit (dB)\" = " << vad_threshold << ".0 \"Min processing threshold (dB)\" = -10.0 \"Max ERB processing threshold (dB)\" = 30.0 \"Max DF processing threshold (dB)\" = -15.0 \"Min Processing Buffer (frames)\" = 0.0 \"Post Filter Beta\" = 0.02 } }\n"
                              << "          { type = builtin name = eq_box  label = bq_peaking  control = { \"Freq\" = 380.0  \"Q\" = 1.2 \"Gain\" = -3.5 } }\n"
                              << "          { type = builtin name = eq_pres label = bq_peaking  control = { \"Freq\" = 3200.0 \"Q\" = 1.0 \"Gain\" = 4.0  } }\n"
                              << "        ]\n"
                              << "        links = [\n"
                              << "          { output = \"hp110:Out\"   input = \"dfnet:Audio In\" }\n"
                              << "          { output = \"dfnet:Audio Out\" input = \"eq_box:In\" }\n"
                              << "          { output = \"eq_box:Out\"  input = \"eq_pres:In\" }\n"
                              << "        ]\n"
                              << "      }\n"
                              << "      audio.channels = 1\n"
                              << "      audio.position = [ MONO ]\n"
                              << "      capture.props  = { node.name = \"" << rnn_ladspa << "\" media.class = Audio/Sink audio.rate = 48000 }\n"
                              << "      playback.props = { node.name = \"" << rnn_remap << "\" media.class = Audio/Source audio.rate = 48000 }\n"
                              << "    }\n"
                              << "  }\n"
                              << "]\n";
                    }
                }

                mod_null_id = std::atoi(run_cmd(
                    "pactl load-module module-null-sink sink_name=" + rnn_null +
                    " rate=48000 channels=1 channel_map=mono sink_properties=priority.driver=5000 2>/dev/null"
                ).c_str());
                mod_ladspa_id = std::atoi(run_cmd(
                    "pactl load-module module-ladspa-sink sink_name=" + rnn_ladspa +
                    " sink_master=" + rnn_null + " master=" + rnn_null +
                    " channels=1 channel_map=mono"
                    " plugin=/usr/lib/mech/libdeep_filter_ladspa.so label=deep_filter_mono control=" +
                    std::to_string(vad_threshold) + ",-10,30,-15," + std::to_string(slot) + ",0.02 2>/dev/null"
                ).c_str());
                mod_feed_id = std::atoi(run_cmd(
                    "pactl load-module module-loopback source=" + raw_mic_src +
                    " sink=" + rnn_ladspa + " latency_msec=25 channels=1 channel_map=mono source_dont_move=true sink_dont_move=true 2>/dev/null"
                ).c_str());
                mod_remap_id = std::atoi(run_cmd(
                    "pactl load-module module-remap-source source_name=" + rnn_remap +
                    " master=" + rnn_null + ".monitor channels=1 channel_map=mono 2>/dev/null"
                ).c_str());

                run_cmd(
                    "pactl suspend-source " + raw_mic_src + " 0 >/dev/null 2>&1 || true; "
                    "pactl set-source-mute " + raw_mic_src + " " + (muted ? "1" : "0") + " >/dev/null 2>&1 || true; "
                    "pactl set-source-volume " + raw_mic_src + " 100% >/dev/null 2>&1 || true; "
                    "pactl suspend-sink " + rnn_null + " 0 >/dev/null 2>&1 || true; "
                    "pactl set-sink-mute " + rnn_null + " 0 >/dev/null 2>&1 || true; "
                    "pactl suspend-sink " + rnn_ladspa + " 0 >/dev/null 2>&1 || true; "
                    "pactl set-sink-mute " + rnn_ladspa + " 0 >/dev/null 2>&1 || true; "
                    "pactl suspend-source " + rnn_remap + " 0 >/dev/null 2>&1 || true; "
                    "pactl set-source-mute " + rnn_remap + " " + (muted ? "1" : "0") + " >/dev/null 2>&1 || true; "
                    "pactl set-source-volume " + rnn_remap + " 120% >/dev/null 2>&1 || true; "
                    "pactl suspend-sink " + bt_sink + " 0 >/dev/null 2>&1 || true; "
                    "pactl set-sink-mute " + bt_sink + " 0 >/dev/null 2>&1 || true"
                );
            }

            int cur_si_count = pulse_vol.set_gain(bt_sink, vol_pct, false);
            if (cur_si_count != last_si_count) {
                last_si_count = cur_si_count;
            }
        }

        if (cached_bt_sink.empty() || cached_raw_mic_src.empty()) {
            std::this_thread::sleep_for(std::chrono::milliseconds(250));
            continue;
        }

        const std::string& bt_sink = cached_bt_sink;
        const std::string& raw_mic_src = cached_raw_mic_src;

        double now_epoch = std::chrono::duration<double>(std::chrono::system_clock::now().time_since_epoch()).count();
        bool recent_ui_drag = ((now_epoch - vol_ts) < 0.8) ||
                              (std::chrono::duration_cast<std::chrono::milliseconds>(now_tp - last_ui_vol_set).count() < 800);

        if (vol_pct != last_applied_vol || bt_sink != last_active_sink) {
            if (bt_sink != last_active_sink) {
                apply_channel_audio_gain(bt_sink, raw_mic_src, rnn_remap, vol_pct, true);
            }
            last_si_count = pulse_vol.set_gain(bt_sink, vol_pct, true);
            last_applied_vol = vol_pct;
            last_active_sink = bt_sink;
            prev_hw_step = vol_to_hw_step(vol_pct);
            last_ui_vol_set = now_tp;
        } else if (!recent_ui_drag) {
            // Fast <1ms in-process libpulse hardware earcup button poll (15 AT+VGS steps -> 0..150% in 10% increments)
            int cur_sink_pct = pulse_vol.get_sink_volume_pct(bt_sink);
            if (cur_sink_pct < 0) {
                last_topo_check = now_tp - std::chrono::seconds(30);
            } else {
                int cur_step = sink_pct_to_hw_step(cur_sink_pct);
                if (prev_hw_step < 0) {
                    prev_hw_step = cur_step;
                } else if (cur_step != prev_hw_step) {
                    prev_hw_step = cur_step;
                    int new_hw_vol = std::clamp(cur_step * 10, 0, 150);
                    last_applied_vol = new_hw_vol;
                    hset_str(rc, ch_key, "volume", std::to_string(new_hw_vol));
                    last_si_count = pulse_vol.set_gain(bt_sink, new_hw_vol, false);
                }
            }
        }

        int cur_mute_int = muted ? 1 : 0;
        if (cur_mute_int != last_applied_mute) {
            last_applied_mute = cur_mute_int;
            if (muted) {
                hset_str(rc, ch_key, "mic_level", "0");
                if (slot == 0) {
                    hset_str(rc, "aparoid:master", "mic_level", "0");
                }
            }
            run_cmd(
                "pactl set-source-mute " + rnn_remap + " " + (muted ? "1" : "0") + " >/dev/null 2>&1 || true; "
                "pactl set-source-mute " + raw_mic_src + " " + (muted ? "1" : "0") + " >/dev/null 2>&1 || true"
            );
        }

        std::string feed_source = use_rnnoise ? rnn_remap : raw_mic_src;
        {
            std::lock_guard<std::mutex> lk(g_rms_mtx);
            g_rms_source = raw_mic_src; // Measure live mic RMS directly from bluez_input.<MAC>.*
        }
        g_slot_online.store(true);

        if (need_topo_check) {
            hset_str(rc, ch_key, "online", "1");
            hset_str(rc, ch_key, "connecting", "0");
            hset_str(rc, ch_key, "sink_name", bt_sink);
            hset_str(rc, ch_key, "active_sink", bt_sink);
            hset_str(rc, ch_key, "raw_source", raw_mic_src);
            hset_str(rc, ch_key, "active_source", feed_source);
            hset_str(rc, ch_key, "codec_profile", cached_codec_profile);
        }

        std::this_thread::sleep_for(std::chrono::milliseconds(25));
    }

    g_slot_online.store(false);
    if (rms_thread.joinable()) {
        rms_thread.join();
    }
    teardown_all_modules();
    if (rc) {
        hset_str(rc, ch_key, "worker_pid", "0");
        redisFree(rc);
    }
    return 0;
}
