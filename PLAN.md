# OpenList on HarmonyOS — 可行性验证计划

目标：验证能否把 OpenList（AListLite 的内核）以 `c-shared .so + NAPI` 的方式跑在鸿蒙应用内。

结论前置：**L0-L2 大概率能过，L3 之后才是真正的坎**。先别写 UI，先证明内核能活。

---

## M0 环境

- [x] Go 工具链：`~/.local/opt/go`（1.27.3，brew 被沙箱挡住改了官方 tarball）
- [x] DevEco Studio（SDK 26.0.0.105 / API 26，`/Applications/DevEco-Studio.app/Contents/sdk/default`）
- [x] 工程骨架：`hap/`，命令行 `hvigorw assembleHap` 可产出 HAP
- [ ] 真机（模拟器是 x86_64，跑不了 arm64 的 Go 库）

## M1 最小 c-shared 探针（关键闸门）

`probe/hello.go` 只做四件事，每一件对应一个未知：

| 探针 | 验证什么 | 失败意味着 |
|---|---|---|
| `HeGoAdd` | `.so` 能否 dlopen | musl emulated TLS 没过，Go runtime 得打补丁 |
| `HeGoPing` | goroutine 能否调度 | 线程模型不兼容 |
| `HeGoStartHTTP` | 能否 `net.Listen` 在 0.0.0.0 | 沙箱禁监听，整个方向作废 |
| `HeGoReadFile` | 沙箱路径能否读写 | 数据目录方案要改 |

命令：`sh scripts/build-probe.sh`，产物进 `probe/libs/arm64-v8a/`。

**这一步过不了就不要往下走了**，先解决工具链，那是有前人踩过的坑（Go runtime 的 TLS 寻址需要改，社区记录是 12 处）。

### 当前状态（2026-11-04）

- [x] 交叉编译通过：`libhegoprobe.so` 5.7MB，NEEDED 只有 `libc.so`
- [x] 静态检查：无 `__tls_get_addr` / emutls 引用；3 个缺失符号是 WEAK（不致命）
- [x] NAPI 桥 `napi_init.cpp` 编译通过，走 dlopen + dlsym
- [x] HAP 构建通过：7.0MB，含 `libs/arm64-v8a/libhego.so` + `libhegoprobe.so`
- [x] HAP 装进模拟器并启动成功（HarmonyOS 6.1.1 / API 24，**未签名也能装**）
- [x] **M1 出结论了：卡在 TLS，Go 库加载不进来**

## M1 ✅ 已攻克：initial-exec TLS

**结论：能跑。** 五个探针在模拟器（HarmonyOS 6.1.1 / API 24）上全部通过：

| 探针 | 结果 |
|---|---|
| diag | `go-probe/1.0` —— .so 成功 dlopen |
| add(1,2) | `3` |
| ping(256) | `640`（256 个 goroutine 求和 32640） |
| startHttp(5244) | `0`，且从 Mac 经 `hdc fport` 请求 `/ping` 返回 `{"ok":true,"hits":32640}` |
| readFile | `18` 字节，沙箱 `filesDir` 可写 |

### 怎么解决的

问题：Go c-shared 产物有一条 `R_AARCH64_TLS_TPREL64`（initial-exec 模型），
鸿蒙的 musl 拒绝 dlopen 进来的库使用它。

关键线索：Go 上游 **PR #75048** 实现了 TLS General Dynamic（arm64 走 TLSDESC），
但没合进任何 release。于是自己打补丁重编工具链：

```sh
sh toolchain/build-go-tlsgd.sh        # 产物：~/.local/opt/go-ohos-tlsgd
```

- 补丁：`toolchain/pr75048-tls-gd.patch`（118 KB，改动 20 个文件）
- 1.27 的 `runtime/cgo/callbacks.go` 结构变了，那一个 hunk 手工补
- 编完 `go` 命令对 c-shared 自动注入 `-tls=GD`，不用手动传参

验证：重编后重定位从 `R_AARCH64_TLS_TPREL64` 变成 `R_AARCH64_TLSDESC`，
且 OHOS 的 libc 确实导出 `__tls_get_addr`（`T __tls_get_addr`），TLSDESC 有实现支撑。

### 走过的弯路（别再试）

| 尝试 | 结果 |
|---|---|
| 加成 `DT_NEEDED` | ✗ 依赖同样是动态加载，一样被拒；且 NAPI 模块整个注册不上 |
| `CGO_CFLAGS += -ftls-model=global-dynamic` | ✗ 这条 reloc 是 Go linker 发的，C 编译器管不着 |
| 官方 Go 1.27.3 | ✗ `go tool link -h` 里没有 `-tls` 开关 |

## M2 ✅ 已完成：OpenList 本体编译

**150 MB 的 `libopenlist.so`，一次编译通过，1.5 分钟。**

- 源码：`reference/AListLiteAndroid/AListLib/sources`（完整 OpenList v4，含 100+ 驱动）
- 包装层：`sources/ohoslib/main.go`，导出 `OpenListStart/Stop/IsRunning/Version`
- 砍掉了 `alitvlib`（阿里云盘 TV，4015 端口无鉴权）
- 重定位 `R_AARCH64_TLSDESC`，NEEDED 只有 `libc.so`

### 第二个坑：os.Args 是空的

`.so` 加载时直接 SIGABRT，黑匣子抓到：

```
panic: runtime error: index out of range [0] with length 0
github.com/spf13/pflag.init()   pflag@v1.0.10/flag.go:1262
```

c-shared 形态没有「程序名」，`os.Args` 长度为 0，而 `pflag` 在包级 init 里读
`os.Args[0]`。修法：`sources/ohosfix/args.go`，被 main 第一个导入，在 pflag 之前执行：

```go
func init() {
	if len(os.Args) == 0 {
		os.Args = []string{"openlist"}
	}
}
```

### 第三个坑（假警报）：shell 里 bind 失败

为了拿 panic 原文，把同一份代码编成**可执行文件**推到 `/data/local/tmp` 跑：

```
[log] start HTTP server @ 0.0.0.0:5244
[log] failed to start http: listen tcp 0.0.0.0:5244: bind: permission denied
```

这是 shell 域的 SELinux 限制，**应用内没有这个问题**（探针在 app 内 bind 5244 成功）。
别被它误导。

## M3 ✅ 已完成：NAPI 桥 + ArkTS 外壳

- `napi_init.cpp`：dlopen 两个库，导出 10 个函数；dlopen 前把 fd 2 重定向到
  `filesDir/openlist/go_stderr.log`，崩溃后下次启动读出来显示（"黑匣子"）
- `Index.ets`：启动/停止按钮、实时状态（每 2 秒探端口）、日志区、探针回归按钮
- 状态判断改成直接 `net.DialTimeout("127.0.0.1:5244")`——`alistlib.IsRunning`
  返回太早，会误报未启动

**实测结果**：`olStart → 0`，`http://127.0.0.1:5244` 返回 `200 / 8359 字节`，
`<title>OpenList</title>`，`/api/public/settings` 返回正常 JSON。

## M4 能力边界实测（决定产品形态）

### 已实测（2026-11-04，模拟器 HarmonyOS 6.1.1 / API 24）

| 场景 | 时长 | 结果 |
|---|---|---|
| 前台 | — | HTTP 200 |
| 回桌面（后台） | 5 分钟 | pid 不变，HTTP 200 全程 |
| 锁屏（`power-shell suspend`） | 3 分钟 | pid 不变，HTTP 200 全程 |
| 唤醒后 | — | HTTP 200 |
| 纯后台（不锁屏不操作） | 10 分钟 | pid 不变，HTTP 200 全程（每 2 分钟采样一次） |

**合计 18 分钟后台/锁屏，服务一次都没断。**

**关键**：应用没有申请任何长时任务（`backgroundTaskManager` 一个都没用），
纯后台状态下进程没被挂起、也没被冻结——HTTP 一直能应答。

### 但这个结论有很大水分

- **模拟器不是真机**。真机有省电策略、应用启动管理、内存压力回收，模拟器三项都弱。
- 18 分钟仍然太短。系统的冻结/回收通常是**小时级**才触发，需要整夜级别的观察。
- 没测「用户主动上滑清掉后台卡片」——那种情况必死。
- 没测低内存（`onMemoryLevel`）下的回收。

下一轮该做：真机 + 至少 1 小时后台 + 上滑清理 + 内存压力。

### 预期（尚未验证）

| 项 | 预期 |
|---|---|
| 前台常驻 | 可以（已证） |
| 退后台 | 短时间可以（已证 5 分钟），长时间未知 |
| audioPlayback 顶替 | 能骗过一阵，属违规，上架必拒 |
| 文件系统 | 只有沙箱，挂不了整盘 |
| 2in1 / PC | TASK_KEEPING 免 ACL，可常驻 ← 唯一合规路径 |

## M5 决策

- 手机/平板：放弃常驻，做"临时服务"或纯客户端
- 2in1：Go 上

---

## 已知坑（按踩到的概率排序）

1. Go 标准工具链编出的 `.so` 在 HarmonyOS 上 dlopen 崩溃 —— musl emulated TLS
2. `gomobile bind` 完全不可用，NAPI 胶水要手写
3. HAP 签名：个人侧载要开发者证书 + 设备注册
4. macOS 27 未在 DevEco 6.0.2 的官方支持列表（写的是 11–15/26），起不来就试 6.1 beta

## M6 alistplayer_ohos 拆解（REA）

HAP 26.7 MB，sha256 310713a7…，40 个成员：

| 文件 | 大小 | 作用 |
|---|---|---|
| `ets/modules.abc` | 540 KB | ArkTS 业务逻辑（很薄） |
| `libs/arm64-v8a/libmpv.so` | 25.9 MB | **标准 mpv**（54 个 `mpv_*` 导出，含 `mpv_render_context_*`） |
| `libs/arm64-v8a/liblibmpv.so` | 103 KB | ArkTS ↔ mpv 的 NAPI 桥 |
| `libc++_shared.so` | 1.2 MB | C++ 运行时 |

`module.json`：`minAPIVersion 60000020`（6.0.0/API20），权限只有 INTERNET + GET_NETWORK_INFO，
bundle `com.duckeaty.alistplayer.huawei`。

桥的导出（demangle 后）共 69 个符号，其中真正是 API 的 24 个：

```
MpvInitialize MpvCreate MpvSetOption MpvSetProperty MpvGetProperty MpvObserveProperty
MpvCommand MpvCommandAsync MpvPollEvents MpvProbeMedia MpvRequestLogMessages
MpvGetVersion MpvIsCreated MpvDestroy
MpvRenderInit MpvRenderAttach MpvRenderDetach MpvRenderResize MpvRenderDestroy
MpvSetGpuNextMode MpvIsGpuNextMode MpvPrepareGpuNextWid
OnSurfaceCreatedCB OnSurfaceChangedCB OnSurfaceDestroyedCB DispatchTouchEventCB
RegisterMpvModule  全局 g_mpv
```

即：mpv 实例管理 + 属性/命令 + 事件轮询 + **XComponent 表面上的 OpenGL 渲染**
（`MpvRenderAttach/Resize` + `OH_NativeXComponent` 回调）。其余 45 个是静态链进来的
libunwind 与 libc++ 符号。

业务层调用的 AList 接口（`modules.abc` 字符串）：
`/api/auth/login/hash`、`/api/public/settings`、`/api/fs/list`、`/api/fs/search`。

**结论**：它没有任何 OpenList 服务端能力，纯客户端；播放靠标准 mpv + 自写 NAPI 桥。
想复刻播放器，桥是唯一要自己写的部分（约 24 个函数 + OpenGL FBO 渲染）。

## M7 一体化 APP（已完成最小可用版）

同一个 HAP 内：Go 的 OpenList 服务端（5244）+ 应用内 ArkWeb 浏览页。

- `pages/Browse.ets`：Web 组件加载 `http://127.0.0.1:5244`，带返回/刷新
- 服务就绪后按钮才可用；`module.json5` 加 `ohos.permission.INTERNET`
- 实测：应用内直接显示 OpenList 首页，文件列表可见（截图 `docs/dev-history/integrated-browser.jpeg`）

**注意**：这是"一个 APP 能干两件事"，不是"自带硬解播放器"。真正的播放器要走上表的
mpv 渲染路线；WebView 里播视频由 ArkWeb 的媒体栈解码，够用但不是 mpv 那套字幕/倍速/选集。

## M8 播放能力诊断（2026-11-04）

在应用内浏览页点开 `/quake/…/21.mkv`，播放器起得来（时长 49:18 读到了），但一直转圈。
日志证据：

```
MediaSessionInfoChanged media avsession before Prepare return for type invalid
MediaSessionController media is preloading, has no mediaSession
audio::OS::Ctor(...) → AOC::Close      ← 建了音频流又立刻关掉
```

**结论**：ArkWeb 的媒体栈认不出 MKV 容器（`type invalid`），不是网络问题、也不是 OpenList 的问题。
WebView 这条路只能播浏览器原生支持的格式（MP4/H.264、WebM 之类）。

### 要真播 MKV，需要 libmpv 那条路

现成材料（都验证过存在）：

| 件 | 来源 | 说明 |
|---|---|---|
| `libmpv.so` 25.9 MB | alistplayer 包内 | 标准 mpv，54 个 `mpv_*` 导出，含 render API |
| `liblibmpv.so` 103 KB | alistplayer 包内 | 闭源 NAPI 桥，24 个函数 |
| 开源桥源码 | github.com/Yebingiscn/SweetVideo（GPL-3.0，121★） | `entry/src/main/cpp/napi_init.cpp` + 435 行 `Index.d.ts`，同样是 XComponent GPU-NEXT 架构 |
| mpv 鸿蒙移植 | atomgit.com/OpenHarmonyPCDeveloper/ohos_mpv_pc | LGPL-2.1，mpv 0.41.0，lycium 构建 |

工作量：XComponent + EGL 渲染上下文 + `mpv_render_context_render` 循环 + 属性观察 + ArkTS 控制器。
SweetVideo 那套大约 2000 行 ArkTS + 一处 napi_init.cpp，可作蓝本（注意 GPL 传染性）。

### 追加：MP4 也不行，根因是编码（2026-11-04 18:52）

换成 `between.steps.s01e10.LDG.mp4`（1:03:37，5.5 GB）同样卡住，于是做了一次隔离实验：
在页面里注入 JS，绕开 ArtPlayer，直接用原生 `<video>` 加载同一个 URL。

```
MEDIA2 try src=http://127.0.0.1:5244/p/quake/…/between.steps.s01e10.LDG.mp4?sign=…
MEDIA2 loadedmetadata rs=1 ns=1                      ← 容器/元数据没问题
MEDIA2 error rs=1 ns=1 err=3:PIPELINE_ERROR_DECODE   ← 解码管线失败
```

**结论：不是容器问题，是编码。** 片源是 4K DV&HDR 的 HEVC，ArkWeb 的媒体管线解不了；
换 MP4 容器当然也解不了。之前的 `AxiosError 404` / `AbortError: play() interrupted`
都是 ArtPlayer 解码失败后的重试，是症状不是病因。

推论：**只要走 ArkWeb，这批片源就播不了**，与用哪个 Web 播放器无关。
要播必须换解码栈 —— 即 libmpv（M6 已把它的接口面摸清楚）。

未验证：ArkWeb 对 H.264 普通 MP4 是否正常（局域网测试页被明文 HTTP 策略挡了，
非 loopback 需要 networkSecurityConfig）。

## M9 自写 mpv 桥（进行中，卡在最后一环）

不依赖任何闭源组件，自己写了 `hap/entry/src/main/cpp/mpv_bridge.cpp`（约 400 行）：
mpv client API + render API + EGL/GLES + XComponent 原生窗口。

**已经打通的**：

| 环节 | 证据 |
|---|---|
| mpv 初始化 | `mpv initialized, api=131077`（2.5.0） |
| EGL 上下文 | `EGL 1.5`，surface 2880x1635 |
| 渲染线程 | `rendered 300 frames`（约 30 fps 稳定出帧） |
| 解码 | `Selected decoder: hevc`（硬解拿不到→软解回退，模拟器无 HEVC 硬解） |
| 音频 | `OHAudio: 48000Hz 2ch` + `renderer started` |
| 播放推进 | 界面时间码走到 `0:16 / 63:37` |

**卡住的**：`eglSwapBuffers` 返回 `EGL_BAD_SURFACE(0x300d)`，画面不显示。
两条路径都试过：`OH_NativeWindow_CreateNativeWindowFromSurfaceId` 与
XComponent `libraryname` 原生回调拿窗口，报同一个错。

**下一步假设（按可能性排序）**

1. EGL display 要用 `eglGetPlatformDisplay(EGL_PLATFORM_OHOS_KHR, ...)`，`EGL_DEFAULT_DISPLAY`
   在这种 surface 上可能绑错后端
2. 需要在创建 surface 的线程上做 swap（当前在渲染线程）
3. 用 `eglSwapBuffersWithDamageKHR` 或先 `OH_NativeWindow_SetBufferHold`
4. 兜底方案：mpv 渲到 FBO/纹理，再用 NativeImage 上传到 XComponent，绕开 EGL 窗口表面

**注**：验证用的 URL 是 OpenList 的 `/p/...?sign=...`；`runJavaScript` 取回 src 时带引号，
已在 Browse 页剥掉——这一条曾导致 mpv 把 URL 当本地路径打开。

### M9 追加：表面交接这条路的实测结论

加了 Init 计数日志后，事实很清楚：

```
Init #1 define_props=0            ← 属性定义成功
Init #1 plain import mode (typeof=0)   ← OH_NATIVE_XCOMPONENT_OBJ 的值是 undefined
Init #2 define_props=0
Init #2 plain import mode (typeof=0)
```

- 两次 Init 都拿不到 XComponent 对象（`napi_typeof` = undefined），所以
  `libraryname` 这套「框架把原生窗口交给你」的机制在本版本上没生效。
  这也解释了为什么始终没有 `surface created` 日志。
- 只剩下 `surfaceId` 那条路，而它造出来的是**第二份**窗口，
  `eglSwapBuffers` 稳定返回 `EGL_BAD_SURFACE`（试过 SURFACE / TEXTURE 两种类型，同样）。
- 去掉 `SET_BUFFER_GEOMETRY`、加 `SET_FORMAT` 都无效。

### 下一步：绕开 EGL 窗口表面

改用 mpv 的**软件渲染输出**：

```
MPV_RENDER_PARAM_SW_SIZE / SW_FORMAT / SW_STRIDE → 一块 RGB 缓冲
   → ArkTS 侧 image.createPixelMap(ArrayBuffer) → Image 组件显示
```

优点：完全不需要 EGL 窗口表面，也就没有 BAD_SURFACE 问题；mpv 的 render API
支持这条路径（`mpv_render_context_render` 带 SW 参数即可）。
代价：每帧一次内存拷贝 + JS 桥传输，得把输出分辨率降到 720p 左右。

这条路我有把握——它不依赖任何未验证的框架行为。

## M10 ✅ mpv 画面上屏（软件渲染 → PixelMap）

**成功**。截图 `docs/dev-history/mpv-playing.jpeg`：`0:16 / 63:37`，帧计数 120，画面正常。

### 最终方案

放弃 EGL 窗口表面（`EGL_BAD_SURFACE` 无解），改走 mpv 的**软件渲染 API**：

```c
mpv_render_context_create(&rctx, mpv, {
    {MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_SW}
});
// 每帧：
mpv_render_context_render(rctx, {
    {MPV_RENDER_PARAM_SW_SIZE,    {w, h}},
    {MPV_RENDER_PARAM_SW_FORMAT,  "rgb0"},
    {MPV_RENDER_PARAM_SW_STRIDE,  &stride},
    {MPV_RENDER_PARAM_SW_POINTER, buf}
});
```

ArkTS 侧：`napi` 返回 ArrayBuffer → `image.createPixelMap(buffer, RGBA_8888)` → `Image(pixelMap)`。
**完全不经过 EGL / XComponent 表面**，所以之前那个 `EGL_BAD_SURFACE` 自然消失。

### 调试过程中踩到的两个坑

1. **`sum=0 b0=0` 不等于没画**：视频是 3840x1600 塞进 640x360，上下有黑边，
   只统计前 4096 字节当然全是 0。差点误判成渲染失败。
2. **`import('x.so')` 动态导入拿到的是空命名空间**，静态 `import x from 'x.so'` 才有效。
   为此浪费了一轮。

### 性能

640x360 + 150ms 轮询 ≈ 6.6 fps（当前上限），每帧一次 ArrayBuffer 拷贝 + PixelMap 重建。
要提高得改：固定 PixelMap + `writeBufferToPixels`，或上 960x540。

---

## M11. 云端片源"为什么报错"—— AVPlayer 5400106 归因（决定性结论）

### 被测片源的真实参数

用 `hdc fport tcp:15244 tcp:5244` 把设备内的 OpenList 端口映射回 Mac，再用 ffprobe 直接探测
云端文件（`/quake/来自：分享/L.恋爱博士/between.steps.s01e10.LDG.mp4`）：

```
codec_name=hevc  profile="Main 10"  width=3840  height=1600  r_frame_rate=24000/1001
codec_name=ac3   (音轨)
size=5.9GB
```

→ 即 **HEVC Main10(10bit) 3840×1600 @ 23.976fps + AC-3**，MP4 容器。
ffprobe 能正常读到这些信息，说明 **网络/签名/OpenList 的 Range 支持都没有问题**，
问题不在"拉流"，在"解码"。

### 报错含义

```
5400106  Unsupported Format: VID_DEC_ERR-video/hevc-unsupport interface, unsupported video decoder type
```

拆开看：
- `VID_DEC_ERR-video/hevc-unsupport interface` = 解封装成功、已经识别出视频流是 HEVC，
  **卡在"创建解码器"这一步**；
- 若地址/容器有问题，错误会出现在 `prepared` 之前（如 -2 / 5400103），而不是这个码。

### 交叉验证（四条独立证据指向同一结论）

| 路径 | 结果 |
|---|---|
| ArkWeb `<video>` 裸测 | `PIPELINE_ERROR_DECODE` |
| OpenList 自带播放器（ArkWeb） | 无限转圈 |
| AVPlayer（本 App） | 5400106 hevc-unsupport |
| mpv `hwdec=auto` | 硬解初始化失败 |
| **mpv 软解（hwdec=no）** | **正常解码出画** |
| **本地 8bit HEVC（640×360）** | **同样 5400106** ← 关键 |

最后一条最关键：我把源文件自己用 x265 编了一个 **8bit** HEVC 小片放进 rawfile，
AVPlayer 报的是一模一样的错。所以**不是 10bit 的问题、不是 4K 的问题、不是容器的问题、
不是网络的问题**——这个模拟器镜像**根本没有 HEVC 解码器**（硬解/软解都没有）。
同一台模拟器上 H.264 一切正常（360p/1080p60/4K30 都零拷贝播放）。

### 真机会怎样

真机（鸿蒙6 手机/平板）SoC 都带 HEVC Main10 硬解，AVPlayer 会直接走零拷贝路径。
AC-3 音轨是真机上另一个需要验证的点（平台解码器未必支持 AC-3，mpv 能自己解）。

### 解决方案：双引擎自动降级（已实现）

Player.ets 现在两条路：

1. **AVPlayer + XComponent surface**（默认）：硬解零拷贝，原画质原帧率。
   - `surfaceId` 必须在 `initialized` 状态里设，再 `prepare()`（设在之前会黑屏）。
   - 尺寸要靠 `on('videoSizeChange')` 事件拿，**没有** `videoWidth/videoHeight` 属性
     （SDK 的 AVPlayer 接口里就查不到，编译期就会报错）。
2. **mpv 软解 + PixelMap**（自动降级）：AVPlayer 一旦抛 5400106，
   自动 `release()` 后切到 mpv SW 渲染，按 `videoSize()` 原始分辨率建两块 PixelMap 交替刷。

实测（模拟器，4K HEVC 云端片）：
- 降级后出画，状态栏 `mpv 原画质 3840x1600（软解）`，时间轴正常推进；
- 帧率受限于 90ms 抓帧间隔 + 4K 软解算力 ≈ 11fps，够验证链路，不够看片；
- 真机走 AVPlayer 硬解则不受此限。

### 零拷贝路径的实测证据（H.264）

本地 4K30 片源：状态栏 `本地 3840x2160`，画面烧录帧计数 `4K30 00:00:03.600 f108`
→ 3.600s × 30fps = 108 帧，**一帧不丢**，证明原分辨率 + 原帧率且全程无 CPU 拷贝。

---

## M12. 跨局域网远程调试真机 —— App 内建反向隧道（已全链路验证，等真机收尾）

### 问题
真机不在 Mac 同一局域网，且 Mac 无公网入站（120.82.32.14 是 NAT 后面的，外部探测 9999 端口超时）、
无 IPv6；鸿蒙 NEXT 无 Tailscale/ZeroTier 客户端（APK 也装不上）；ClashBox 是出站代理，方向不对。

### 方案：App 内建反向隧道（不依赖任何账号、任何 VPN）
```
Mac hdc tconn 127.0.0.1:16001
   → broker(Mac, Go) ── wss 出站 ──> Cloudflare 边缘(免费 quick tunnel)
   → 手机 App 内 ohostunnel(Go, 纯标准库手写 WS 客户端)
   → 手机本机 127.0.0.1:<无线调试端口> (hdcd)
```
帧协议：`[1B type][4B streamID][4B len][payload]`，type=OPEN/OPEN_OK/OPEN_FAIL/DATA/CLOSE，
多流复用单条 WS；25s ping 保活（Cloudflare 100s 空闲超时）；断线指数退避自动重连。

### 已验证（模拟器 + 真实公网）
- broker↔tunneltest 本机联调：curl 16001 → 目标端口数据往返 ✅
- 走真实 Cloudflare 边缘（wss://xxx.trycloudflare.com）：穿透取回模拟器内 OpenList JSON ✅
- 模拟器 App（libopenlist.so 内 ohostunnel）：connected:true，数据面双向 ✅
- broker 竞态 panic（phone 置空后 pump 协程 sendFrame）已修复 ✅
- App 设置持久化（AppStorage），支持自定义入口/令牌/主机/端口 ✅

### 模拟器上验证不了的最后一步
模拟器固件禁用 tmode（`E001300 Not support tmode for Emulator`），
hdcd 只走虚拟 USB，guest 里 5 个 TCP 监听（62110/43745/38245/39125/18899）都不是 hdc 通道。
→ "App 桥到 hdcd 无线调试端口"这步只能在真机上闭环（真机开发者选项有"无线调试"开关，
打开即监听 TCP，官方文档：hdc tconn IP:port 即连，无需配对）。

### 真机部署清单（签名由用户自行解决）
1. **签名**：DevEco → File → Project Structure → Signing Configs → 勾选 Automatically generate signature
   → 登录华为开发者账号（个人免费）。debug Profile 需包含真机 UDID（`hdc shell bm get --udid` 获取，
   USB 连一次即得；DevEco 自动签名会自动注册已连接设备）。
2. **安装**：签名后 `hdc install -r entry-default-signed.hap`，或 DevEco 直接 Run。
3. **手机侧**：设置→系统→开发者选项→打开"无线调试"（记住显示的端口）；
   打开 App → 填 入口/令牌/主机127.0.0.1/端口=无线调试端口 → 启动隧道。
4. **Mac 侧**：`tools/tunnel/start-remote-debug.sh` 一键起 broker+公网入口，然后
   `hdc tconn 127.0.0.1:16001` → 全功能远程（shell/install/uitest 截屏点按/hilog）。

### 注意
- trycloudflare URL 每次重启会变，App 设置已持久化，变了在 App 里改入口即可。
- 若手机网络访问 Cloudflare 受阻，可开 ClashBox 全局让 App 出站走代理。
- 组件：broker=`tools/tunnel/broker/`（Go+gorilla），App 侧=`sources/ohostunnel/tunnel.go`
  （编进 libopenlist.so，导出 OpenListTunnelStart/Stop/Status/Free），NAPI=hego.tunnelStart/Stop/Status。
