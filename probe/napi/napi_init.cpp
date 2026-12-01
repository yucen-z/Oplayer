#include <dlfcn.h>
#include <cstdio>
#include <cstring>
#include "napi/native_api.h"

// 所有对 Go 库的调用都走 dlopen/dlsym，不在链接期绑定。
// 原因：如果 libhegoprobe.so 在加载阶段就崩（musl TLS），链接期绑定会让整个 HAP 起不来；
// 走动态加载则崩在可控的那一次调用上，日志里能看到是谁炸的。

namespace {

constexpr const char *kLibName = "libhegoprobe.so";

void *g_handle = nullptr;
char g_lastError[512] = {0};

void *LoadLib() {
    if (g_handle != nullptr) {
        return g_handle;
    }
    g_handle = dlopen(kLibName, RTLD_NOW | RTLD_LOCAL);
    if (g_handle == nullptr) {
        const char *err = dlerror();
        snprintf(g_lastError, sizeof(g_lastError), "%s", err ? err : "unknown dlopen error");
    }
    return g_handle;
}

napi_value MakeInt(napi_env env, int32_t v) {
    napi_value out = nullptr;
    napi_create_int32(env, v, &out);
    return out;
}

napi_value MakeString(napi_env env, const char *s) {
    napi_value out = nullptr;
    napi_create_string_utf8(env, s, NAPI_AUTO_LENGTH, &out);
    return out;
}

int32_t ArgInt(napi_env env, napi_value v, int32_t fallback) {
    int32_t out = fallback;
    if (napi_get_value_int32(env, v, &out) != napi_ok) {
        return fallback;
    }
    return out;
}

// diag(): 返回 dlopen 的状态，失败时给出 dlerror
napi_value Diag(napi_env env, napi_callback_info) {
    if (LoadLib() == nullptr) {
        char buf[600];
        snprintf(buf, sizeof(buf), "dlopen failed: %s", g_lastError);
        return MakeString(env, buf);
    }
    auto ver = reinterpret_cast<char *(*)()>(dlsym(g_handle, "HeGoVersion"));
    if (ver == nullptr) {
        return MakeString(env, "loaded, but HeGoVersion not found");
    }
    return MakeString(env, ver());
}

napi_value Add(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t a = argc > 0 ? ArgInt(env, args[0], 0) : 0;
    int32_t b = argc > 1 ? ArgInt(env, args[1], 0) : 0;
    if (LoadLib() == nullptr) {
        return MakeInt(env, -1000);
    }
    auto fn = reinterpret_cast<int32_t (*)(int32_t, int32_t)>(dlsym(g_handle, "HeGoAdd"));
    if (fn == nullptr) {
        return MakeInt(env, -1001);
    }
    return MakeInt(env, fn(a, b));
}

napi_value Ping(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t n = argc > 0 ? ArgInt(env, args[0], 64) : 64;
    if (LoadLib() == nullptr) {
        return MakeInt(env, -1000);
    }
    auto fn = reinterpret_cast<int32_t (*)(int32_t)>(dlsym(g_handle, "HeGoPing"));
    if (fn == nullptr) {
        return MakeInt(env, -1001);
    }
    return MakeInt(env, fn(n));
}

napi_value StartHttp(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t port = argc > 0 ? ArgInt(env, args[0], 5244) : 5244;
    if (LoadLib() == nullptr) {
        return MakeInt(env, -1000);
    }
    auto fn = reinterpret_cast<int32_t (*)(int32_t)>(dlsym(g_handle, "HeGoStartHTTP"));
    if (fn == nullptr) {
        return MakeInt(env, -1001);
    }
    return MakeInt(env, fn(port));
}

napi_value StopHttp(napi_env env, napi_callback_info) {
    if (LoadLib() == nullptr) {
        return MakeInt(env, -1000);
    }
    auto fn = reinterpret_cast<int32_t (*)()>(dlsym(g_handle, "HeGoStopHTTP"));
    if (fn == nullptr) {
        return MakeInt(env, -1001);
    }
    return MakeInt(env, fn());
}

napi_value ReadFile(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    size_t len = 0;
    char dir[1024] = {0};
    if (argc > 0) {
        napi_get_value_string_utf8(env, args[0], dir, sizeof(dir), &len);
    }
    if (LoadLib() == nullptr) {
        return MakeInt(env, -1000);
    }
    auto fn = reinterpret_cast<int32_t (*)(char *)>(dlsym(g_handle, "HeGoReadFile"));
    if (fn == nullptr) {
        return MakeInt(env, -1001);
    }
    return MakeInt(env, fn(dir));
}

napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"diag", nullptr, Diag, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"add", nullptr, Add, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"ping", nullptr, Ping, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startHttp", nullptr, StartHttp, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stopHttp", nullptr, StopHttp, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"readFile", nullptr, ReadFile, nullptr, nullptr, nullptr, napi_default, nullptr},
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
