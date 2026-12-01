# Windows 上重建 OpenList HarmonyOS 工程

> 2026-11-04 从 macOS 迁移到 Windows 后整理。macOS 侧的说明见 `HANDOFF.md`。

## 环境（本机实际路径）

| 件 | 路径 | 备注 |
|---|---|---|
| Go（官方） | `D:\tool\go1.27.3` | 阿里云镜像下载，zip 版 |
| Go（打过 TLS-GD 补丁） | `D:\tool\go-tlsgd-build\go` | 本机重编产物，出 so 必须用它 |
| DevEco Studio | `D:\tool\DevEco Studio` | 26.0.0.865，自带 SDK / node / ohpm / hvigor |
| SDK native 联接 | `D:\ohsdk` → `...\sdk\default\openharmony\native` | 目录联接，只为消除路径空格 |
| hdc | `D:\tool\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe` | Ver 3.2.0f |

## 一、重编 Go 工具链（只需一次）

Windows 上没有 `make.bash`，用 `make.bat`：

```bash
cd D:/tool/go-tlsgd-build/go/src
GOROOT_BOOTSTRAP='D:\tool\go1.27.3' cmd //c make.bat
```

前置步骤（第一次时做过）：

1. `cp -R D:/tool/go1.27.3 D:/tool/go-tlsgd-build/go`
2. `patch -p1 < toolchain/pr75048-tls-gd.patch`
3. **`src/runtime/cgo/callbacks.go` 那个 hunk 必定失败**（1.27 结构调整），按 `toolchain/build-go-tlsgd.sh` 里的写法手工把 `x_cgo_isglibc` 那段追加到文件末尾，再删掉 `.rej`。

约 2 分 40 秒。验证：`D:/tool/go-tlsgd-build/go/bin/go.exe version`。

## 二、编 libopenlist.so

关键点：SDK 里的 `aarch64-unknown-linux-ohos-clang` **是个 sh 包装脚本，Windows 不能用**，
要直接调 `clang.exe` 并把 wrapper 里的参数补上（尤其是 `-D__MUSL__`）：

```bash
cd reference/AListLiteAndroid/AListLib/sources
export GOROOT=/d/tool/go-tlsgd-build/go PATH="$GOROOT/bin:$PATH"
export GOOS=linux GOARCH=arm64 CGO_ENABLED=1 GOTOOLCHAIN=local
export GOPROXY=https://goproxy.cn,direct GOSUMDB=off
export CC="D:/ohsdk/llvm/bin/clang.exe"
export CGO_CFLAGS="--target=aarch64-linux-ohos -D__MUSL__ --sysroot=D:/ohsdk/sysroot"
export CGO_LDFLAGS="--target=aarch64-linux-ohos --sysroot=D:/ohsdk/sysroot"
go build -buildmode=c-shared -ldflags="-s -w" -o ../../../../hap/entry/libs/arm64-v8a/libopenlist.so ./ohoslib
```

**验收**（决定能否在鸿蒙上 dlopen）：

```bash
/d/ohsdk/llvm/bin/llvm-readelf.exe -r libopenlist.so | grep -i tls
# 必须是 R_AARCH64_TLSDESC；如果是 R_AARCH64_TLS_TPREL64，说明用错工具链了
```

## 三、打 HAP + 装机

```bash
cd hap
export DEVECO_SDK_HOME="D:/tool/DevEco Studio/sdk"
export PATH="/d/tool/DevEco Studio/tools/node:/d/tool/DevEco Studio/tools/ohpm/bin:/d/tool/DevEco Studio/tools/hvigor/bin:$PATH"
hvigorw assembleHap --mode module -p product=default --no-daemon
hdc -t <设备号> install -r entry/build/default/outputs/default/entry-default-signed.hap
```

签名用 DevEco 自动生成的整套材料（`~/.ohos/config/default_hap_*`），
`build-profile.json5` 里的 `signingConfigs` 由 IDE 的「Automatically generate signature」写入。
注意：**未签名的 HAP 装不上**，会报 `code:9568320 no signature file`。

## 四、这次踩到的三个坑

1. **包初始化顺序**（最坑）
   `ohosfix` 原本是零依赖叶子包，靠「第一个被导入」抢在 `pflag` 之前补 `os.Args`。
   往它里面加 `net/http` / `crypto/tls` 之后顺序被打乱，`pflag.init()` 读到空 `os.Args[0]`：

   ```
   panic: runtime error: index out of range [0] with length 0
   github.com/spf13/pflag.init()
   ```

   结果整个 so 在 `dlopen` 阶段就 SIGABRT，而且此时 stderr 还没重定向，日志全丢。
   → 结论：**`ohosfix` 必须保持零依赖**，功能代码放别的包（现在 DNS 在 `ohosdns`）。

2. **加载期崩溃看不到 panic**
   `RedirectStderr` 是在 `olStart` 里做的，但 `dlopen` 更早（页面计时器调 `olRunning` 就会触发）。
   已在 `napi_init.cpp` 的 `Load()` 里加 `BootRedirect()`，把 fd 2 抢在 dlopen 前指到
   `<filesDir>/openlist/go_stderr_boot.log`。以后再遇到加载期崩溃，直接 `hdc file recv` 这个文件。

3. **读应用沙箱日志**
   `hdc shell` 没有权限，但 `hdc file recv` 用 hdcd 的身份能读：

   ```bash
   hdc file recv /data/app/el2/100/base/io.github.oplayer.harmony/haps/entry/files/openlist/go_stderr.log ./x.log
   ```

## 五、DNS 问题与修法

现象：所有外部域名 `lookup xxx on <dns>:53: i/o timeout`，`localhost` 也要查 DNS。

排查结论：
- 系统侧解析是好的（`ping drive.quark.cn` 正常），但它走 netd 的 DNS 代理；
- `/etc/resolv.conf` 里是 `114.114.114.114` / `8.8.8.8`，这两个在当前网络（ClashBox TUN）连不通；
- `/etc/hosts` 不存在；
- Go 的纯 Go 解析器恰恰直接发 UDP:53 → 全挂。

修法（`ohosdns` 包）：
1. 进程内起最小 DNS 服务（UDP+TCP），把 `net.DefaultResolver` 指过去 —— 这样 `net.Dial`、
   `net/http`、OpenList 自己的出站请求全部自动受益，不用改调用点；
2. `localhost` 一类在本地直接回答，不再外发；
3. 外部域名优先 DoH（连 IP + 域名 SNI，证书照常校验），再退显式 UDP 上游轮询；
4. 成功答案缓存 60 秒；
5. 懒加载：由 `OpenListStart` 触发 `EnsureResolver()`，**不放在 init 里**。

验证：夸克网盘目录可正常列出、视频可在线播放；Go 日志里 `lookup` 报错归零。
