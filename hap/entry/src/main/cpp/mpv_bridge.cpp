// mpv NAPI 桥：
//   - 默认路径：vo=gpu-next 直接绑定 XComponent 的 OHNativeWindow（零额外 EGL 拷贝）
//   - 降级路径：vo=libmpv 软件渲染到 RGBA 缓冲
//   - 所有耗时的 mpv_command / 属性轮询均在后台线程执行，永不阻塞 ArkTS UI 线程

#include <ace/xcomponent/native_interface_xcomponent.h>
#include <hilog/log.h>
#include <mpv/client.h>
#include <mpv/render.h>
#include <native_window/external_window.h>

#include <atomic>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <deque>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

#include "napi/native_api.h"

namespace {

#undef LOG_TAG
#define LOG_TAG "MpvBridge"

// 轻量进程内环形日志：记录关键 LOGI/LOGE 便于导出诊断包（零磁盘 IO 开销）
std::mutex g_diagMu;
std::deque<std::string> g_diagRing;
constexpr size_t kMaxDiagLines = 240;

std::string NormalizeHilogFmt(const char *fmt) {
    std::string out;
    if (fmt == nullptr) {
        return out;
    }
    out.reserve(strlen(fmt));
    for (const char *p = fmt; *p != '\0'; ++p) {
        if (*p == '%' && p[1] == '{') {
            if (strncmp(p + 2, "public}", 7) == 0) {
                out.push_back('%');
                p += 8;
                continue;
            }
            if (strncmp(p + 2, "private}", 8) == 0) {
                out.push_back('%');
                p += 9;
                continue;
            }
        }
        out.push_back(*p);
    }
    return out;
}

void RecordMpvDiag(char level, const char *fmt, ...) {
    if (fmt == nullptr) {
        return;
    }
    std::string cleanFmt = NormalizeHilogFmt(fmt);
    char msg[512] = {0};
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof(msg), cleanFmt.c_str(), ap);
    va_end(ap);

    auto now = std::chrono::system_clock::now();
    auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(now.time_since_epoch()) % 1000;
    std::time_t tt = std::chrono::system_clock::to_time_t(now);
    struct tm tmBuf {};
    localtime_r(&tt, &tmBuf);
    char line[600] = {0};
    snprintf(line, sizeof(line), "[%02d:%02d:%02d.%03lld] [%c] %s",
             tmBuf.tm_hour, tmBuf.tm_min, tmBuf.tm_sec,
             static_cast<long long>(ms.count()), level, msg);

    std::lock_guard<std::mutex> lk(g_diagMu);
    if (g_diagRing.size() >= kMaxDiagLines) {
        g_diagRing.pop_front();
    }
    g_diagRing.emplace_back(line);
}

#define LOGI(...)                                                                \
    do {                                                                         \
        OH_LOG_Print(LOG_APP, LOG_INFO, 0x0000, LOG_TAG, __VA_ARGS__);           \
        RecordMpvDiag('I', __VA_ARGS__);                                         \
    } while (0)
#define LOGE(...)                                                                \
    do {                                                                         \
        OH_LOG_Print(LOG_APP, LOG_ERROR, 0x0000, LOG_TAG, __VA_ARGS__);          \
        RecordMpvDiag('E', __VA_ARGS__);                                         \
    } while (0)

constexpr int32_t kMaxSwDim = 8192;

// 保护 mpv 句柄与窗口生命周期；任何调用 mpv_command / mpv_get_property 的后台线程
// 均持有 g_mpvMu，避免与 MpvDestroyCb 产生 use-after-free。
std::mutex g_mpvMu;
mpv_handle *g_mpv = nullptr;
mpv_render_context *g_rctx = nullptr;
bool g_nativeVo = true;
bool g_mpvInitialized = false;
bool g_swMode = false;

OHNativeWindow *g_window = nullptr;
bool g_windowOwned = false; // true: 由 CreateNativeWindowFromSurfaceId 拥有；false: 借自 XComponent + Reference
OH_NativeXComponent *g_xc = nullptr;
std::string g_pendingUrl;

std::atomic<int> g_width{0};
std::atomic<int> g_height{0};

int32_t g_swW = 960;
int32_t g_swH = 540;
std::vector<unsigned char> g_swBuf;

// ---------------------------------------------------------------------------
// 属性缓存线程（250ms 周期刷入缓存，NAPI 读取永不阻塞 UI 线程）
// ---------------------------------------------------------------------------
std::mutex g_propMu;
std::unordered_map<std::string, double> g_numCache;
std::unordered_map<std::string, std::string> g_strCache;
std::set<std::string> g_wantNum;
std::set<std::string> g_wantStr;

std::thread g_propThread;
std::mutex g_propWakeMu;
std::condition_variable g_propWake;
bool g_propRun = false;
bool g_propDirty = false;

// ---------------------------------------------------------------------------
// 命令队列线程（所有 loadfile / seek / set / pause 均在后台串行执行）
// ---------------------------------------------------------------------------
std::thread g_cmdThread;
std::mutex g_cmdMu;
std::condition_variable g_cmdCv;
std::deque<std::vector<std::string>> g_cmdQueue;
bool g_cmdRun = false;

void ReleaseWindowLocked() {
    if (g_window == nullptr) {
        return;
    }
    if (g_windowOwned) {
        OH_NativeWindow_DestroyNativeWindow(g_window);
    } else {
        OH_NativeWindow_NativeObjectUnreference(g_window);
    }
    g_window = nullptr;
    g_windowOwned = false;
}

void StoreWindowLocked(OHNativeWindow *win, bool owned) {
    if (win == g_window && owned == g_windowOwned) {
        return;
    }
    ReleaseWindowLocked();
    if (win != nullptr) {
        if (!owned) {
            OH_NativeWindow_NativeObjectReference(win);
        }
        g_window = win;
        g_windowOwned = owned;
    }
}

void CmdLoop() {
    for (;;) {
        std::vector<std::string> args;
        {
            std::unique_lock<std::mutex> lk(g_cmdMu);
            g_cmdCv.wait(lk, [] { return !g_cmdQueue.empty() || !g_cmdRun; });
            if (!g_cmdRun) {
                break;
            }
            args = std::move(g_cmdQueue.front());
            g_cmdQueue.pop_front();
        }
        if (args.empty()) {
            continue;
        }
        std::lock_guard<std::mutex> lk(g_mpvMu);
        if (g_mpv == nullptr || !g_mpvInitialized) {
            continue;
        }
        std::vector<const char *> c;
        c.reserve(args.size() + 1);
        for (auto &a : args) {
            c.push_back(a.c_str());
        }
        c.push_back(nullptr);
        int rc = mpv_command(g_mpv, c.data());
        if (rc < 0) {
            LOGI("cmd %{public}s rc=%{public}d", args[0].c_str(), rc);
        }
    }
}

void StartCmdQueue() {
    if (g_cmdThread.joinable()) {
        return;
    }
    {
        std::lock_guard<std::mutex> lk(g_cmdMu);
        g_cmdRun = true;
    }
    g_cmdThread = std::thread(CmdLoop);
}

void StopCmdQueue() {
    {
        // 必须持锁改条件谓词，避免丢失唤醒导致 join() 永久死锁
        std::lock_guard<std::mutex> lk(g_cmdMu);
        g_cmdRun = false;
        g_cmdQueue.clear();
    }
    g_cmdCv.notify_all();
    if (g_cmdThread.joinable()) {
        g_cmdThread.join();
    }
}

void EnqueueCmd(std::vector<std::string> args, bool dropPendingSeeks) {
    {
        std::lock_guard<std::mutex> lk(g_cmdMu);
        if (dropPendingSeeks) {
            for (auto it = g_cmdQueue.begin(); it != g_cmdQueue.end();) {
                if (!it->empty() && (*it)[0] == "seek") {
                    it = g_cmdQueue.erase(it);
                } else {
                    ++it;
                }
            }
        }
        g_cmdQueue.push_back(std::move(args));
    }
    g_cmdCv.notify_one();
}

void RefreshProps() {
    std::vector<std::string> nums;
    std::vector<std::string> strs;
    {
        std::lock_guard<std::mutex> lk(g_propMu);
        nums.assign(g_wantNum.begin(), g_wantNum.end());
        strs.assign(g_wantStr.begin(), g_wantStr.end());
    }
    std::lock_guard<std::mutex> mpvLk(g_mpvMu);
    if (g_mpv == nullptr || !g_mpvInitialized) {
        return;
    }
    for (const auto &n : nums) {
        double v = 0;
        if (mpv_get_property(g_mpv, n.c_str(), MPV_FORMAT_DOUBLE, &v) >= 0) {
            std::lock_guard<std::mutex> lk(g_propMu);
            g_numCache[n] = v;
        }
    }
    for (const auto &n : strs) {
        char *s = mpv_get_property_string(g_mpv, n.c_str());
        {
            std::lock_guard<std::mutex> lk(g_propMu);
            g_strCache[n] = s ? s : "";
        }
        if (s != nullptr) {
            mpv_free(s);
        }
    }
}

void PropCacheLoop() {
    for (;;) {
        {
            std::lock_guard<std::mutex> lk(g_propWakeMu);
            if (!g_propRun) {
                break;
            }
            g_propDirty = false;
        }
        RefreshProps();
        std::unique_lock<std::mutex> lk(g_propWakeMu);
        g_propWake.wait_for(lk, std::chrono::milliseconds(250), [] { return !g_propRun || g_propDirty; });
        if (!g_propRun) {
            break;
        }
    }
}

void StartPropCache() {
    if (g_propThread.joinable()) {
        return;
    }
    {
        std::lock_guard<std::mutex> lk(g_propMu);
        const char *nums[] = {
            "time-pos", "duration", "demuxer-cache-duration", "demuxer-cache-time",
            "cache-speed", "frame-drop-count", "decoder-frame-drop-count",
            "estimated-vf-fps", "width", "height", "aid", "sid",
            "volume", "track-list/count", "mistimed-frame-count",
            "vo-delayed-frame-count", "display-fps", "container-fps",
        };
        for (const char *n : nums) {
            g_wantNum.insert(n);
        }
        const char *strs[] = {"hwdec-current", "media-title", "path", "idle-active"};
        for (const char *n : strs) {
            g_wantStr.insert(n);
        }
    }
    {
        std::lock_guard<std::mutex> lk(g_propWakeMu);
        g_propRun = true;
        g_propDirty = true;
    }
    g_propThread = std::thread(PropCacheLoop);
    LOGI("prop cache started");
}

void StopPropCache() {
    {
        std::lock_guard<std::mutex> lk(g_propWakeMu);
        g_propRun = false;
        g_propDirty = true;
    }
    g_propWake.notify_all();
    if (g_propThread.joinable()) {
        g_propThread.join();
    }
}

void WakePropCache() {
    {
        std::lock_guard<std::mutex> lk(g_propWakeMu);
        g_propDirty = true;
    }
    g_propWake.notify_all();
}

napi_value MakeInt(napi_env env, int32_t v) {
    napi_value out = nullptr;
    napi_create_int32(env, v, &out);
    return out;
}

napi_value MakeDouble(napi_env env, double v) {
    napi_value out = nullptr;
    napi_create_double(env, v, &out);
    return out;
}

napi_value MakeUndefined(napi_env env) {
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

bool ArgString(napi_env env, napi_value v, std::string &out) {
    if (v == nullptr) {
        return false;
    }
    size_t len = 0;
    if (napi_get_value_string_utf8(env, v, nullptr, 0, &len) != napi_ok) {
        return false;
    }
    out.resize(len);
    if (len == 0) {
        return true;
    }
    return napi_get_value_string_utf8(env, v, out.data(), len + 1, &len) == napi_ok;
}

bool ParseSurfaceId(const std::string &id, uint64_t &out) {
    if (id.empty()) {
        return false;
    }
    errno = 0;
    char *end = nullptr;
    unsigned long long v = strtoull(id.c_str(), &end, 10);
    if (errno != 0 || end == id.c_str() || *end != '\0' || v == 0) {
        return false;
    }
    out = static_cast<uint64_t>(v);
    return true;
}

bool ValidSwDim(int32_t w, int32_t h) {
    return w >= 1 && w <= kMaxSwDim && h >= 1 && h <= kMaxSwDim;
}

bool SafeSwBytes(int32_t w, int32_t h, size_t &bytesOut) {
    if (!ValidSwDim(w, h)) {
        return false;
    }
    size_t sw = static_cast<size_t>(w);
    size_t sh = static_cast<size_t>(h);
    if (sw > SIZE_MAX / 4 / sh) {
        return false;
    }
    bytesOut = sw * sh * 4;
    return true;
}

// 必须在持有 g_mpvMu 时调用
bool StartNativeVoLocked(OHNativeWindow *win, bool owned, int w, int h) {
    if (g_mpv == nullptr) {
        if (owned && win != nullptr) {
            OH_NativeWindow_DestroyNativeWindow(win);
        }
        return false;
    }
    if (g_mpvInitialized) {
        if (owned && win != nullptr && win != g_window) {
            OH_NativeWindow_DestroyNativeWindow(win);
        }
        return true;
    }
    if (win == nullptr) {
        LOGE("native vo: null window");
        return false;
    }
    StoreWindowLocked(win, owned);
    if (w > 0) {
        g_width.store(w);
    }
    if (h > 0) {
        g_height.store(h);
    }
    int64_t wid = static_cast<int64_t>(reinterpret_cast<uintptr_t>(g_window));
    int rc = mpv_set_option(g_mpv, "wid", MPV_FORMAT_INT64, &wid);
    LOGI("native vo: wid=0x%{public}llx rc=%{public}d", static_cast<unsigned long long>(wid), rc);
    if (mpv_initialize(g_mpv) < 0) {
        LOGE("native vo: mpv_initialize failed");
        ReleaseWindowLocked();
        mpv_terminate_destroy(g_mpv);
        g_mpv = nullptr;
        g_mpvInitialized = false;
        return false;
    }
    g_mpvInitialized = true;
    LOGI("native vo ready %{public}dx%{public}d", g_width.load(), g_height.load());
    if (!g_pendingUrl.empty()) {
        EnqueueCmd({"loadfile", g_pendingUrl}, false);
    }
    return true;
}

void OnSurfaceCreatedCB(OH_NativeXComponent *component, void *window) {
    uint64_t width = 0;
    uint64_t height = 0;
    OH_NativeXComponent_GetXComponentSize(component, window, &width, &height);
    LOGI("surface created %{public}llux%{public}llu", static_cast<unsigned long long>(width),
         static_cast<unsigned long long>(height));
    g_width.store(static_cast<int>(width));
    g_height.store(static_cast<int>(height));
    bool needStartWorkers = false;
    {
        std::lock_guard<std::mutex> lk(g_mpvMu);
        auto *win = reinterpret_cast<OHNativeWindow *>(window);
        StoreWindowLocked(win, false);
        if (g_mpv != nullptr && g_nativeVo && !g_mpvInitialized) {
            if (StartNativeVoLocked(g_window, false, g_width.load(), g_height.load())) {
                needStartWorkers = true;
            }
        }
    }
    if (needStartWorkers) {
        StartCmdQueue();
        StartPropCache();
    }
}

void OnSurfaceChangedCB(OH_NativeXComponent *component, void *window) {
    uint64_t width = 0;
    uint64_t height = 0;
    OH_NativeXComponent_GetXComponentSize(component, window, &width, &height);
    g_width.store(static_cast<int>(width));
    g_height.store(static_cast<int>(height));
    LOGI("surface changed %{public}dx%{public}d", g_width.load(), g_height.load());
}

void OnSurfaceDestroyedCB(OH_NativeXComponent *, void *) {
    LOGI("surface destroyed");
    std::lock_guard<std::mutex> lk(g_mpvMu);
    if (!g_windowOwned) {
        ReleaseWindowLocked();
    }
}

// init() —— 创建 mpv 实例（延后到 attach 拿到 wid 再 mpv_initialize）
napi_value MpvInitCb(napi_env env, napi_callback_info) {
    bool needStartWorkers = false;
    {
        std::lock_guard<std::mutex> lk(g_mpvMu);
        if (g_mpv != nullptr) {
            return MakeInt(env, 0);
        }
        g_mpv = mpv_create();
        if (g_mpv == nullptr) {
            LOGE("mpv_create failed");
            return MakeInt(env, -1);
        }
        g_nativeVo = true;
        g_swMode = false;
        g_mpvInitialized = false;

        mpv_set_option_string(g_mpv, "vo", "gpu-next");
        // 显式指定鸿蒙硬解。hwdec=auto 等价于 auto-safe，只尝试 mpv 内置白名单里的解码器，
        // 自行移植的 ohcodec 不在名单里，结果会静默回落到 CPU 软解，高码率 HEVC 明显卡顿。
        // 列表依次尝试，全部失败时 mpv 自动回落软解。
        mpv_set_option_string(g_mpv, "hwdec", "ohcodec,ohcodec-copy");
        mpv_set_option_string(g_mpv, "keep-open", "yes");
        mpv_set_option_string(g_mpv, "idle", "yes");
        mpv_set_option_string(g_mpv, "terminal", "no");
        mpv_set_option_string(g_mpv, "msg-level", "all=warn");
        mpv_set_option_string(g_mpv, "audio-client-name", "OpenList");
        mpv_set_option_string(g_mpv, "audio-channels", "stereo");
        mpv_set_option_string(g_mpv, "audio-pitch-correction", "yes");
        mpv_set_option_string(g_mpv, "audio-samplerate", "48000");
        mpv_set_option_string(g_mpv, "tone-mapping", "mobius");
        mpv_set_option_string(g_mpv, "hdr-compute-peak", "no");
        mpv_set_option_string(g_mpv, "target-peak", "200");
        mpv_set_option_string(g_mpv, "dither-depth", "no");
        mpv_set_option_string(g_mpv, "display-fps", "60");
        mpv_set_option_string(g_mpv, "video-sync", "audio");
        mpv_set_option_string(g_mpv, "interpolation", "no");
        mpv_set_option_string(g_mpv, "vd-lavc-dr", "yes");
        mpv_set_option_string(g_mpv, "sub-fonts-dir", "/system/fonts");
        mpv_set_option_string(g_mpv, "sub-font", "HarmonyOS Sans SC");
        mpv_set_option_string(g_mpv, "scale", "bilinear");
        mpv_set_option_string(g_mpv, "dscale", "bilinear");
        mpv_set_option_string(g_mpv, "cscale", "bilinear");

        if (g_window != nullptr) {
            if (!StartNativeVoLocked(g_window, g_windowOwned, g_width.load(), g_height.load())) {
                return MakeInt(env, -2);
            }
            needStartWorkers = true;
        }
    }
    if (needStartWorkers) {
        StartCmdQueue();
        StartPropCache();
    }
    return MakeInt(env, 0);
}

// attach(surfaceId, width, height)
napi_value MpvAttachCb(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 3) {
        return MakeInt(env, -1);
    }
    std::string id;
    int32_t w = 0;
    int32_t h = 0;
    if (!ArgString(env, args[0], id) || napi_get_value_int32(env, args[1], &w) != napi_ok ||
        napi_get_value_int32(env, args[2], &h) != napi_ok) {
        return MakeInt(env, -2);
    }
    uint64_t sid = 0;
    if (!ParseSurfaceId(id, sid)) {
        return MakeInt(env, -2);
    }

    bool needStartWorkers = false;
    {
        std::lock_guard<std::mutex> lk(g_mpvMu);
        if (g_mpv == nullptr) {
            return MakeInt(env, -1);
        }
        if (g_nativeVo && g_mpvInitialized) {
            return MakeInt(env, 0);
        }
        OHNativeWindow *win = nullptr;
        if (OH_NativeWindow_CreateNativeWindowFromSurfaceId(sid, &win) != 0 || win == nullptr) {
            return MakeInt(env, -5);
        }
        if (!StartNativeVoLocked(win, true, w > 0 ? w : g_width.load(), h > 0 ? h : g_height.load())) {
            return MakeInt(env, -3);
        }
        needStartWorkers = true;
    }
    if (needStartWorkers) {
        StartCmdQueue();
        StartPropCache();
    }
    return MakeInt(env, 0);
}

// load(url: string)
napi_value MpvLoadCb(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string url;
    if (argc < 1 || !ArgString(env, args[0], url) || url.empty()) {
        return MakeInt(env, -2);
    }
    bool ready = false;
    {
        std::lock_guard<std::mutex> lk(g_mpvMu);
        if (g_mpv == nullptr) {
            return MakeInt(env, -1);
        }
        g_pendingUrl = url;
        ready = g_mpvInitialized && (!g_swMode || g_rctx != nullptr);
    }
    if (!ready) {
        LOGI("load deferred until mpv initialized");
        return MakeInt(env, 0);
    }
    LOGI("loadfile queued: %{public}.80s", url.c_str());
    EnqueueCmd({"loadfile", url}, false);
    return MakeInt(env, 0);
}

// command(name: string, ...args)
napi_value MpvCommandCb(napi_env env, napi_callback_info info) {
    size_t argc = 0;
    napi_get_cb_info(env, info, &argc, nullptr, nullptr, nullptr);
    if (argc < 1 || argc > 16) {
        return MakeInt(env, -1);
    }
    napi_value args[16] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    {
        std::lock_guard<std::mutex> lk(g_mpvMu);
        if (g_mpv == nullptr) {
            return MakeInt(env, -1);
        }
    }
    std::vector<std::string> cmd;
    cmd.reserve(argc);
    for (size_t i = 0; i < argc; i++) {
        std::string v;
        if (!ArgString(env, args[i], v)) {
            return MakeInt(env, -2);
        }
        cmd.push_back(std::move(v));
    }
    bool isSeek = !cmd.empty() && cmd[0] == "seek";
    EnqueueCmd(std::move(cmd), isSeek);
    return MakeInt(env, 0);
}

// setOption(name, value)
napi_value MpvSetOptionCb(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string k;
    std::string v;
    if (argc < 2 || !ArgString(env, args[0], k) || !ArgString(env, args[1], v) || k.empty()) {
        return MakeInt(env, -2);
    }
    std::lock_guard<std::mutex> lk(g_mpvMu);
    if (g_mpv == nullptr) {
        return MakeInt(env, -1);
    }
    if (g_mpvInitialized) {
        EnqueueCmd({"set", k, v}, false);
        return MakeInt(env, 0);
    }
    return MakeInt(env, mpv_set_option_string(g_mpv, k.c_str(), v.c_str()));
}

// pause(paused: boolean) —— 走命令队列避免阻塞 UI 线程，且判空保护
napi_value MpvPauseCb(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    bool paused = false;
    if (argc < 1 || napi_get_value_bool(env, args[0], &paused) != napi_ok) {
        return MakeInt(env, -2);
    }
    {
        std::lock_guard<std::mutex> lk(g_mpvMu);
        if (g_mpv == nullptr) {
            return MakeInt(env, -1);
        }
    }
    EnqueueCmd({"set", "pause", paused ? "yes" : "no"}, false);
    return MakeInt(env, 0);
}

// seek(seconds: number)
napi_value MpvSeekCb(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    double sec = 0;
    if (argc < 1 || napi_get_value_double(env, args[0], &sec) != napi_ok || !std::isfinite(sec)) {
        return MakeInt(env, -2);
    }
    if (sec < 0) {
        sec = 0;
    }
    {
        std::lock_guard<std::mutex> lk(g_mpvMu);
        if (g_mpv == nullptr) {
            return MakeInt(env, -1);
        }
    }
    char buf[32];
    snprintf(buf, sizeof(buf), "%.3f", sec);
    EnqueueCmd({"seek", std::string(buf), "absolute"}, true);
    return MakeInt(env, 0);
}

// getNumber(name: string) -> number（只读缓存，永不阻塞 UI 线程）
napi_value MpvGetNumberCb(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string name;
    if (argc < 1 || !ArgString(env, args[0], name) || name.empty()) {
        return MakeDouble(env, NAN);
    }
    {
        std::lock_guard<std::mutex> lk(g_mpvMu);
        if (g_mpv == nullptr) {
            return MakeDouble(env, NAN);
        }
    }
    double v = NAN;
    bool miss = false;
    {
        std::lock_guard<std::mutex> lk(g_propMu);
        auto it = g_numCache.find(name);
        if (it != g_numCache.end()) {
            v = it->second;
        } else {
            g_wantNum.insert(name);
            miss = true;
        }
    }
    if (miss) {
        WakePropCache();
    }
    return MakeDouble(env, v);
}

// getString(name: string) -> string（只读缓存，永不阻塞 UI 线程）
napi_value MpvGetStringCb(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string name;
    if (argc < 1 || !ArgString(env, args[0], name) || name.empty()) {
        napi_value empty = nullptr;
        napi_create_string_utf8(env, "", 0, &empty);
        return empty;
    }
    {
        std::lock_guard<std::mutex> lk(g_mpvMu);
        if (g_mpv == nullptr) {
            napi_value empty = nullptr;
            napi_create_string_utf8(env, "", 0, &empty);
            return empty;
        }
    }
    std::string v;
    bool miss = false;
    {
        std::lock_guard<std::mutex> lk(g_propMu);
        auto it = g_strCache.find(name);
        if (it != g_strCache.end()) {
            v = it->second;
        } else {
            g_wantStr.insert(name);
            miss = true;
        }
    }
    if (miss) {
        WakePropCache();
    }
    napi_value out = nullptr;
    napi_create_string_utf8(env, v.c_str(), NAPI_AUTO_LENGTH, &out);
    return out;
}

napi_value MpvStatusCb(napi_env env, napi_callback_info) {
    {
        std::lock_guard<std::mutex> lk(g_mpvMu);
        if (g_mpv == nullptr) {
            napi_value out = nullptr;
            napi_create_string_utf8(env, "destroyed", NAPI_AUTO_LENGTH, &out);
            return out;
        }
    }
    char buf[256] = {0};
    std::string idle;
    std::string title;
    std::string path;
    bool miss = false;
    {
        std::lock_guard<std::mutex> lk(g_propMu);
        const char *keys[] = {"idle-active", "media-title", "path"};
        std::string *outs[] = {&idle, &title, &path};
        for (int i = 0; i < 3; i++) {
            auto it = g_strCache.find(keys[i]);
            if (it != g_strCache.end()) {
                *outs[i] = it->second;
            } else {
                g_wantStr.insert(keys[i]);
                miss = true;
            }
        }
    }
    if (miss) {
        WakePropCache();
    }
    snprintf(buf, sizeof(buf), "idle=%s title=%s path=%.24s", idle.c_str(), title.c_str(), path.c_str());
    napi_value out = nullptr;
    napi_create_string_utf8(env, buf, NAPI_AUTO_LENGTH, &out);
    return out;
}

napi_value MpvDiagLogCb(napi_env env, napi_callback_info) {
    std::string joined;
    {
        std::lock_guard<std::mutex> lk(g_diagMu);
        joined.reserve(g_diagRing.size() * 64);
        for (const auto &line : g_diagRing) {
            joined.append(line);
            joined.push_back('\n');
        }
    }
    napi_value out = nullptr;
    napi_create_string_utf8(env, joined.c_str(), joined.size(), &out);
    return out;
}

// ---------- 软件渲染路径（vo=libmpv -> RGBA 缓冲）----------

bool InitSwRenderLocked(int32_t w, int32_t h) {
    size_t bytes = 0;
    if (!SafeSwBytes(w, h, bytes)) {
        LOGE("sw render invalid size %{public}dx%{public}d", w, h);
        return false;
    }
    g_swW = w;
    g_swH = h;
    g_swBuf.assign(bytes, 0);

    mpv_render_param params[] = {
        {MPV_RENDER_PARAM_API_TYPE, const_cast<char *>(MPV_RENDER_API_TYPE_SW)},
        {MPV_RENDER_PARAM_INVALID, nullptr},
    };
    if (mpv_render_context_create(&g_rctx, g_mpv, params) < 0) {
        LOGE("sw render context create failed");
        std::vector<unsigned char>().swap(g_swBuf);
        return false;
    }
    g_swMode = true;
    g_nativeVo = false;
    LOGI("sw render ready %{public}dx%{public}d", w, h);
    if (!g_pendingUrl.empty()) {
        EnqueueCmd({"loadfile", g_pendingUrl}, false);
    }
    return true;
}

// initSw(w, h)
napi_value MpvInitSwCb(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t w = 960;
    int32_t h = 540;
    if (argc > 0 && napi_get_value_int32(env, args[0], &w) != napi_ok) {
        return MakeInt(env, -2);
    }
    if (argc > 1 && napi_get_value_int32(env, args[1], &h) != napi_ok) {
        return MakeInt(env, -2);
    }
    if (!ValidSwDim(w, h)) {
        return MakeInt(env, -2);
    }

    bool needStartWorkers = false;
    {
        std::lock_guard<std::mutex> lk(g_mpvMu);
        // 若已有非 SW 实例，拒绝复用以免把 SW render_context 挂到 vo=gpu-next 上
        if (g_mpv != nullptr && !g_swMode) {
            return MakeInt(env, -4);
        }
        if (g_mpv == nullptr) {
            g_mpv = mpv_create();
            if (g_mpv == nullptr) {
                return MakeInt(env, -1);
            }
            g_nativeVo = false;
            g_swMode = false;
            mpv_set_option_string(g_mpv, "vo", "libmpv");
            mpv_set_option_string(g_mpv, "hwdec", "no");
            mpv_set_option_string(g_mpv, "keep-open", "yes");
            mpv_set_option_string(g_mpv, "idle", "yes");
            mpv_set_option_string(g_mpv, "terminal", "no");
            mpv_set_option_string(g_mpv, "msg-level", "all=warn");
            mpv_set_option_string(g_mpv, "audio-client-name", "OpenList");
            mpv_set_option_string(g_mpv, "audio-channels", "stereo");
            mpv_set_option_string(g_mpv, "audio-pitch-correction", "yes");
            mpv_set_option_string(g_mpv, "audio-samplerate", "48000");
            mpv_set_option_string(g_mpv, "sub-fonts-dir", "/system/fonts");
            mpv_set_option_string(g_mpv, "sub-font", "HarmonyOS Sans SC");
            if (mpv_initialize(g_mpv) < 0) {
                LOGE("initSw: mpv_initialize failed");
                mpv_terminate_destroy(g_mpv);
                g_mpv = nullptr;
                g_mpvInitialized = false;
                return MakeInt(env, -2);
            }
            g_mpvInitialized = true;
            needStartWorkers = true;
        }
        if (g_rctx == nullptr) {
            if (!InitSwRenderLocked(w, h)) {
                return MakeInt(env, -3);
            }
        }
    }
    if (needStartWorkers) {
        StartCmdQueue();
        StartPropCache();
    }
    return MakeInt(env, 0);
}

// videoSize() -> [w, h]（从缓存读取，不阻塞 UI 线程）
napi_value MpvVideoSizeCb(napi_env env, napi_callback_info) {
    int32_t v[2] = {0, 0};
    {
        std::lock_guard<std::mutex> lk(g_propMu);
        auto iw = g_numCache.find("width");
        auto ih = g_numCache.find("height");
        if (iw != g_numCache.end() && ih != g_numCache.end() &&
            std::isfinite(iw->second) && std::isfinite(ih->second) &&
            iw->second >= 1.0 && iw->second <= static_cast<double>(kMaxSwDim) &&
            ih->second >= 1.0 && ih->second <= static_cast<double>(kMaxSwDim)) {
            long lw = std::lround(iw->second);
            long lh = std::lround(ih->second);
            v[0] = static_cast<int32_t>(lw);
            v[1] = static_cast<int32_t>(lh);
        }
    }
    if (v[0] > 0 && v[1] > 0) {
        std::lock_guard<std::mutex> lk(g_mpvMu);
        size_t bytes = 0;
        if (g_swMode && (g_swW != v[0] || g_swH != v[1]) && SafeSwBytes(v[0], v[1], bytes)) {
            g_swW = v[0];
            g_swH = v[1];
            g_swBuf.assign(bytes, 0);
            LOGI("sw size -> %{public}dx%{public}d", g_swW, g_swH);
        }
    }
    napi_value out = nullptr;
    napi_create_array_with_length(env, 2, &out);
    for (int i = 0; i < 2; i++) {
        napi_value n = nullptr;
        napi_create_int32(env, v[i], &n);
        napi_set_element(env, out, i, n);
    }
    return out;
}

// frame() -> ArrayBuffer | undefined
napi_value MpvFrameCb(napi_env env, napi_callback_info) {
    std::lock_guard<std::mutex> lk(g_mpvMu);
    if (!g_swMode || g_rctx == nullptr) {
        return MakeUndefined(env);
    }
    size_t bytes = 0;
    if (!SafeSwBytes(g_swW, g_swH, bytes)) {
        return MakeUndefined(env);
    }
    if (g_swBuf.size() != bytes) {
        g_swBuf.assign(bytes, 0);
    }
    if (g_swBuf.empty()) {
        return MakeUndefined(env);
    }
    int size[2] = {g_swW, g_swH};
    // MPV_RENDER_PARAM_SW_STRIDE 严格要求 size_t*（arm64 上为 8 字节）
    size_t stride = static_cast<size_t>(g_swW) * 4;
    mpv_render_param full[] = {
        {MPV_RENDER_PARAM_SW_SIZE, size},
        {MPV_RENDER_PARAM_SW_FORMAT, const_cast<char *>("rgb0")},
        {MPV_RENDER_PARAM_SW_STRIDE, &stride},
        {MPV_RENDER_PARAM_SW_POINTER, g_swBuf.data()},
        {MPV_RENDER_PARAM_INVALID, nullptr},
    };
    int rrc = mpv_render_context_render(g_rctx, full);
    if (rrc < 0) {
        LOGE("sw render failed rc=%{public}d", rrc);
        return MakeUndefined(env);
    }

    napi_value ab = nullptr;
    void *data = nullptr;
    if (napi_create_arraybuffer(env, g_swBuf.size(), &data, &ab) != napi_ok || data == nullptr) {
        return MakeUndefined(env);
    }
    memcpy(data, g_swBuf.data(), g_swBuf.size());
    return ab;
}

napi_value MpvSwSizeCb(napi_env env, napi_callback_info) {
    int32_t v[2] = {0, 0};
    {
        std::lock_guard<std::mutex> lk(g_mpvMu);
        v[0] = g_swW;
        v[1] = g_swH;
    }
    napi_value out = nullptr;
    napi_create_array_with_length(env, 2, &out);
    for (int i = 0; i < 2; i++) {
        napi_value n = nullptr;
        napi_create_int32(env, v[i], &n);
        napi_set_element(env, out, i, n);
    }
    return out;
}

napi_value MpvDestroyCb(napi_env env, napi_callback_info) {
    // 先通知 mpv 异步中止在途网络/解码操作，降低 join 等待时长
    {
        std::lock_guard<std::mutex> lk(g_mpvMu);
        if (g_mpv != nullptr && g_mpvInitialized) {
            const char *quitCmd[] = {"quit", nullptr};
            mpv_command_async(g_mpv, 0, quitCmd);
        }
    }
    StopCmdQueue();
    StopPropCache();

    {
        std::lock_guard<std::mutex> lk(g_mpvMu);
        if (g_rctx != nullptr) {
            mpv_render_context_free(g_rctx);
            g_rctx = nullptr;
        }
        if (g_mpv != nullptr) {
            mpv_terminate_destroy(g_mpv);
            g_mpv = nullptr;
        }
        g_mpvInitialized = false;
        g_swMode = false;
        g_nativeVo = true;
        g_pendingUrl.clear();
        g_swW = 960;
        g_swH = 540;
        std::vector<unsigned char>().swap(g_swBuf);
        ReleaseWindowLocked();
    }
    {
        std::lock_guard<std::mutex> lk(g_propMu);
        g_numCache.clear();
        g_strCache.clear();
        g_wantNum.clear();
        g_wantStr.clear();
    }
    g_width.store(0);
    g_height.store(0);
    return MakeInt(env, 0);
}

// reattach(surfaceId, w, h) —— 原生 vo 模式下仅更新尺寸记录
napi_value MpvReattachCb(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr, nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    if (argc < 3) {
        return MakeInt(env, -1);
    }
    std::string id;
    int32_t w = 0;
    int32_t h = 0;
    if (!ArgString(env, args[0], id) || napi_get_value_int32(env, args[1], &w) != napi_ok ||
        napi_get_value_int32(env, args[2], &h) != napi_ok) {
        return MakeInt(env, -2);
    }
    std::lock_guard<std::mutex> lk(g_mpvMu);
    if (g_mpv == nullptr) {
        return MakeInt(env, -1);
    }
    if (w > 0) {
        g_width.store(w);
    }
    if (h > 0) {
        g_height.store(h);
    }
    LOGI("reattach(native) %{public}dx%{public}d", g_width.load(), g_height.load());
    return MakeInt(env, 0);
}

napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"init", nullptr, MpvInitCb, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"reattach", nullptr, MpvReattachCb, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"attach", nullptr, MpvAttachCb, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"load", nullptr, MpvLoadCb, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"command", nullptr, MpvCommandCb, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setOption", nullptr, MpvSetOptionCb, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"pause", nullptr, MpvPauseCb, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"seek", nullptr, MpvSeekCb, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getNumber", nullptr, MpvGetNumberCb, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getString", nullptr, MpvGetStringCb, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"status", nullptr, MpvStatusCb, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"diagLog", nullptr, MpvDiagLogCb, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"initSw", nullptr, MpvInitSwCb, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"frame", nullptr, MpvFrameCb, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"swSize", nullptr, MpvSwSizeCb, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"videoSize", nullptr, MpvVideoSizeCb, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"destroy", nullptr, MpvDestroyCb, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    static int initCount = 0;
    napi_status st = napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    LOGI("Init #%{public}d define_props=%{public}d", ++initCount, static_cast<int>(st));

    napi_value xcObj = nullptr;
    napi_valuetype xcType = napi_undefined;
    if (napi_get_named_property(env, exports, "OH_NATIVE_XCOMPONENT_OBJ", &xcObj) == napi_ok) {
        napi_typeof(env, xcObj, &xcType);
    }
    if (xcType == napi_object || xcType == napi_external) {
        void *native = nullptr;
        if (napi_unwrap(env, xcObj, &native) == napi_ok && native != nullptr) {
            g_xc = reinterpret_cast<OH_NativeXComponent *>(native);
            static OH_NativeXComponent_Callback cb;
            cb.OnSurfaceCreated = OnSurfaceCreatedCB;
            cb.OnSurfaceChanged = OnSurfaceChangedCB;
            cb.OnSurfaceDestroyed = OnSurfaceDestroyedCB;
            cb.DispatchTouchEvent = nullptr;
            OH_NativeXComponent_RegisterCallback(g_xc, &cb);
            LOGI("Init #%{public}d XCOMPONENT mode, callbacks registered", initCount);
        } else {
            LOGI("Init #%{public}d xc prop present but unwrap failed", initCount);
        }
    } else {
        LOGI("Init #%{public}d plain import mode (typeof=%{public}d)", initCount, static_cast<int>(xcType));
    }
    return exports;
}

napi_module g_module = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "mpvbridge",
    .nm_priv = nullptr,
    .reserved = {0},
};

} // namespace

extern "C" __attribute__((constructor)) void RegisterMpvBridgeModule(void) {
    napi_module_register(&g_module);
}
