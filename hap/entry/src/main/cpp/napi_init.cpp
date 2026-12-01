#include <cerrno>
#include <cstdio>
#include <cstring>
#include <dlfcn.h>
#include <fcntl.h>
#include <mutex>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

#include "napi/native_api.h"

// OpenList 动态库 NAPI 桥：
//   - 通过 dlopen/dlsym 懒加载 libopenlist.so，避免链接期强绑定
//   - 提供同步与 napi_create_async_work 异步两套接口，避免 150MB dlopen / TCP 探测 / 关闭阻塞 UI 线程
//   - 在首次加载前重定向 fd 2 到沙箱文件，捕获 Go panic 堆栈

namespace {

std::mutex g_olMu;
void *g_ol = nullptr;
std::string g_lastError;
bool g_stderrRedirected = false;

bool SafeDup2Stderr(int fd) {
    if (fd < 0) {
        return false;
    }
    if (fd == STDERR_FILENO) {
        return true;
    }
    int rc = -1;
    do {
        rc = dup2(fd, STDERR_FILENO);
    } while (rc < 0 && errno == EINTR);
    // 仅当 fd != STDERR_FILENO 时才关闭原描述符，防止误关 fd 2
    close(fd);
    return rc >= 0;
}

// dlopen 期间 Go 的 fatal panic 只写 fd 2；若 ArkTS 尚未调用 RedirectStderr，
// 先兜底到默认沙箱路径，避免覆写已经配置好的 go_stderr.log。
void BootRedirectLocked() {
    if (g_stderrRedirected) {
        return;
    }
    g_stderrRedirected = true;
    const char *dir = "/data/storage/el2/base/haps/entry/files/openlist";
    mkdir(dir, 0755);
    std::string path = std::string(dir) + "/go_stderr_boot.log";
    int fd = open(path.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
    SafeDup2Stderr(fd);
}

void RedirectStderr(const std::string &dir) {
    if (dir.empty()) {
        return;
    }
    std::lock_guard<std::mutex> lk(g_olMu);
    mkdir(dir.c_str(), 0755);
    std::string path = dir + "/go_stderr.log";
    // 启动覆写前将上次非空日志轮转到 go_stderr.prev.log，防止 Go panic 闪退后重启冲掉现场
    struct stat st {};
    if (stat(path.c_str(), &st) == 0 && st.st_size > 0) {
        std::string prevPath = dir + "/go_stderr.prev.log";
        rename(path.c_str(), prevPath.c_str());
    }
    int fd = open(path.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (SafeDup2Stderr(fd)) {
        g_stderrRedirected = true;
    }
}

void *OpenListHandle(std::string *errOut = nullptr) {
    std::lock_guard<std::mutex> lk(g_olMu);
    if (g_ol != nullptr) {
        return g_ol;
    }
    BootRedirectLocked();
    g_ol = dlopen("libopenlist.so", RTLD_NOW | RTLD_LOCAL);
    if (g_ol == nullptr) {
        const char *err = dlerror();
        g_lastError = err ? err : "unknown dlopen error";
        if (errOut != nullptr) {
            *errOut = g_lastError;
        }
    }
    return g_ol;
}

napi_value MakeInt(napi_env env, int32_t v) {
    napi_value out = nullptr;
    napi_create_int32(env, v, &out);
    return out;
}

napi_value MakeString(napi_env env, const char *s) {
    napi_value out = nullptr;
    const char *safe = (s != nullptr) ? s : "";
    napi_create_string_utf8(env, safe, NAPI_AUTO_LENGTH, &out);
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

int32_t RunOlStart(const std::string &dir) {
    if (dir.empty()) {
        return -1;
    }
    RedirectStderr(dir);
    void *h = OpenListHandle();
    if (h == nullptr) {
        return -1000;
    }
    auto fn = reinterpret_cast<int32_t (*)(const char *)>(dlsym(h, "OpenListStart"));
    if (fn == nullptr) {
        return -1001;
    }
    return fn(dir.c_str());
}

int32_t RunOlStop() {
    void *h = nullptr;
    {
        std::lock_guard<std::mutex> lk(g_olMu);
        h = g_ol;
    }
    if (h == nullptr) {
        return 1;
    }
    auto fn = reinterpret_cast<int32_t (*)()>(dlsym(h, "OpenListStop"));
    return fn ? fn() : -1001;
}

int32_t RunOlRunning() {
    void *h = nullptr;
    {
        std::lock_guard<std::mutex> lk(g_olMu);
        h = g_ol;
    }
    if (h == nullptr) {
        return 0;
    }
    auto fn = reinterpret_cast<int32_t (*)()>(dlsym(h, "OpenListIsRunning"));
    return fn ? fn() : -1001;
}

std::string RunOlCStringCall(const char *sym, const char *missingMsg) {
    std::string dlErr;
    void *h = OpenListHandle(&dlErr);
    if (h == nullptr) {
        return "dlopen failed: " + dlErr;
    }
    auto fn = reinterpret_cast<char *(*)()>(dlsym(h, sym));
    if (fn == nullptr) {
        return missingMsg;
    }
    auto freeFn = reinterpret_cast<void (*)(char *)>(dlsym(h, "OpenListFree"));
    char *s = fn();
    std::string result = s ? s : "";
    if (s != nullptr && freeFn != nullptr) {
        freeFn(s);
    }
    return result;
}

// 读取日志尾部最多 8191 字节，确保捕获文件末尾的 Go panic 堆栈并避免截断多字节 UTF-8。
std::string ReadCrashLogTail(const std::string &dir) {
    if (dir.empty()) {
        return "";
    }
    std::string path = dir + "/go_stderr.log";
    FILE *f = fopen(path.c_str(), "rb");
    if (f == nullptr) {
        return "";
    }
    if (fseek(f, 0, SEEK_END) != 0) {
        fclose(f);
        return "";
    }
    long total = ftell(f);
    if (total <= 0) {
        fclose(f);
        return "";
    }
    constexpr long kMaxTail = 8191;
    long offset = (total > kMaxTail) ? (total - kMaxTail) : 0;
    if (fseek(f, offset, SEEK_SET) != 0) {
        fclose(f);
        return "";
    }
    std::string buf(static_cast<size_t>(total - offset), '\0');
    size_t n = fread(buf.data(), 1, buf.size(), f);
    fclose(f);
    buf.resize(n);
    if (offset > 0) {
        // 跳过可能被截断的 UTF-8 续字节（10xxxxxx）
        size_t skip = 0;
        while (skip < buf.size() && (static_cast<unsigned char>(buf[skip]) & 0xC0) == 0x80) {
            skip++;
        }
        if (skip > 0) {
            buf.erase(0, skip);
        }
    }
    return buf;
}

// ---------- 同步 NAPI 接口 ----------

napi_value OlStart(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string dir;
    if (argc < 1 || !ArgString(env, args[0], dir)) {
        return MakeInt(env, -1);
    }
    return MakeInt(env, RunOlStart(dir));
}

napi_value OlStop(napi_env env, napi_callback_info) {
    return MakeInt(env, RunOlStop());
}

napi_value OlRunning(napi_env env, napi_callback_info) {
    return MakeInt(env, RunOlRunning());
}

napi_value OlVersion(napi_env env, napi_callback_info) {
    std::string ver = RunOlCStringCall("OpenListVersion", "loaded, symbol missing");
    return MakeString(env, ver.c_str());
}

napi_value OlPrefetchToken(napi_env env, napi_callback_info) {
    std::string tok = RunOlCStringCall("OpenListPrefetchToken", "");
    if (tok.rfind("dlopen failed:", 0) == 0) {
        return MakeString(env, "");
    }
    return MakeString(env, tok.c_str());
}

napi_value OlCrashLog(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string dir;
    if (argc < 1 || !ArgString(env, args[0], dir)) {
        return MakeString(env, "");
    }
    std::string content = ReadCrashLogTail(dir);
    return MakeString(env, content.c_str());
}

// ---------- 异步 NAPI 接口（避免阻塞 UI 主线程） ----------

enum class AsyncOp { Start, Stop, Running, Version };

struct AsyncWorkCtx {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    AsyncOp op = AsyncOp::Running;
    std::string arg;
    int32_t intResult = 0;
    std::string strResult;
};

void ExecuteAsyncWork(napi_env, void *data) {
    auto *ctx = static_cast<AsyncWorkCtx *>(data);
    switch (ctx->op) {
        case AsyncOp::Start:
            ctx->intResult = RunOlStart(ctx->arg);
            break;
        case AsyncOp::Stop:
            ctx->intResult = RunOlStop();
            break;
        case AsyncOp::Running:
            ctx->intResult = RunOlRunning();
            break;
        case AsyncOp::Version:
            ctx->strResult = RunOlCStringCall("OpenListVersion", "loaded, symbol missing");
            break;
    }
}

void CompleteAsyncWork(napi_env env, napi_status status, void *data) {
    auto *ctx = static_cast<AsyncWorkCtx *>(data);
    napi_value val = nullptr;
    if (status == napi_ok) {
        if (ctx->op == AsyncOp::Version) {
            val = MakeString(env, ctx->strResult.c_str());
        } else {
            val = MakeInt(env, ctx->intResult);
        }
        napi_resolve_deferred(env, ctx->deferred, val);
    } else {
        napi_value errMsg = MakeString(env, "async work cancelled");
        napi_reject_deferred(env, ctx->deferred, errMsg);
    }
    napi_delete_async_work(env, ctx->work);
    delete ctx;
}

napi_value ScheduleAsync(napi_env env, AsyncOp op, const char *name, std::string arg = "") {
    auto *ctx = new AsyncWorkCtx();
    ctx->op = op;
    ctx->arg = std::move(arg);

    napi_value promise = nullptr;
    if (napi_create_promise(env, &ctx->deferred, &promise) != napi_ok) {
        delete ctx;
        return nullptr;
    }
    napi_value resName = MakeString(env, name);
    if (napi_create_async_work(env, nullptr, resName, ExecuteAsyncWork, CompleteAsyncWork, ctx, &ctx->work) !=
        napi_ok) {
        napi_value errVal = MakeString(env, "failed to create async work");
        napi_reject_deferred(env, ctx->deferred, errVal);
        delete ctx;
        return promise;
    }
    if (napi_queue_async_work(env, ctx->work) != napi_ok) {
        napi_delete_async_work(env, ctx->work);
        napi_value errVal = MakeString(env, "failed to queue async work");
        napi_reject_deferred(env, ctx->deferred, errVal);
        delete ctx;
        return promise;
    }
    return promise;
}

napi_value OlStartAsync(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string dir;
    if (argc < 1 || !ArgString(env, args[0], dir)) {
        dir.clear();
    }
    return ScheduleAsync(env, AsyncOp::Start, "hego.olStartAsync", std::move(dir));
}

napi_value OlStopAsync(napi_env env, napi_callback_info) {
    return ScheduleAsync(env, AsyncOp::Stop, "hego.olStopAsync");
}

napi_value OlRunningAsync(napi_env env, napi_callback_info) {
    return ScheduleAsync(env, AsyncOp::Running, "hego.olRunningAsync");
}

napi_value OlVersionAsync(napi_env env, napi_callback_info) {
    return ScheduleAsync(env, AsyncOp::Version, "hego.olVersionAsync");
}

napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"olStart", nullptr, OlStart, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"olStop", nullptr, OlStop, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"olRunning", nullptr, OlRunning, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"olVersion", nullptr, OlVersion, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"olPrefetchToken", nullptr, OlPrefetchToken, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"olCrashLog", nullptr, OlCrashLog, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"olStartAsync", nullptr, OlStartAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"olStopAsync", nullptr, OlStopAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"olRunningAsync", nullptr, OlRunningAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"olVersionAsync", nullptr, OlVersionAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

napi_module g_module = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "hego",
    .nm_priv = nullptr,
    .reserved = {0},
};

} // namespace

extern "C" __attribute__((constructor)) void RegisterHegoModule(void) {
    napi_module_register(&g_module);
}
