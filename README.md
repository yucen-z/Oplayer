# Oplayer

HarmonyOS 上的网盘视频播放器。把 [OpenList](https://github.com/OpenListTeam/OpenList)（AList 的社区分叉）整个 Go 服务端编译成 `.so`，跑在鸿蒙应用里，再用系统 AVPlayer 播放，播不了的片源用 mpv 兜底。

> `libopenlist.so`（约 158MB）超过 GitHub 单文件上限，不在仓库里，需要按下文「构建」自行编译。

**状态**：已在 HarmonyOS 真机与模拟器（6.1.1 / API 24）上测试。

## 截图

截图待更新（界面已整体改版，旧截图移到了 `docs/dev-history/`，仅作开发记录）。

## 安装

从 [Releases](https://github.com/LuicenZhang/Oplayer/releases) 下载 `Oplayer-*-unsigned.hap`。

**未签名的包只能装在模拟器上**，真机会拒绝安装。真机需要自行签名后安装，见下文。

### 模拟器

1. 安装 [DevEco Studio](https://developer.huawei.com/consumer/cn/deveco-studio/)，在 Device Manager 里启动一台 HarmonyOS 模拟器。
2. 把 `.hap` 文件拖进模拟器窗口；或者用命令行：

   ```sh
   HDC=/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains/hdc   # Windows 在 DevEco 安装目录 sdk\default\openharmony\toolchains\hdc.exe
   $HDC install -r Oplayer-1.2.1-unsigned.hap
   $HDC shell aa start -a EntryAbility -b io.github.oplayer.harmony
   ```

### 真机

鸿蒙真机只装签过名的包，签名证书绑定你自己的华为账号和设备。

1. 克隆本仓库，用 DevEco Studio 打开 `hap/` 目录。
2. 按下文「构建」编译 `libopenlist.so`，放进 `hap/entry/libs/arm64-v8a/`。
3. 手机打开开发者模式和 USB 调试，连上电脑。
4. DevEco 里 File → Project Structure → Signing Configs，登录华为账号，勾选 Automatically generate signature。
5. 点 Run，DevEco 会签名并装到手机上。

## 目录

```
hap/                    鸿蒙工程（可直接用 DevEco 打开，也可命令行构建）
  entry/src/main/cpp/   NAPI 桥：dlopen 两个 Go 库 + 崩溃黑匣子
  entry/libs/arm64-v8a/ libopenlist.so(150M) / libhegoprobe.so(5.7M)
  entry/src/main/ets/   ArkTS 控制面板
probe/                  最小探针（TLS / goroutine / 监听 / 文件读写）
toolchain/              打补丁的 Go 工具链构建脚本 + 官方 PR 补丁
reference/              OpenList + AListLite 源码（含 ohoslib 包装层、ohosfix）
scripts/                探针交叉编译脚本
PLAN.md                 验证路线与三个坑的完整记录
BUILD.md                构建/安装命令
```

## 三个必须跨过的坑

**1. initial-exec TLS**（`R_AARCH64_TLS_TPREL64`）
Go 的 c-shared 产物用 IE TLS 模型，musl 系不允许 dlopen 进来的库使用它：
`initial-exec TLS resolves to dynamic definition`。
解法：Go 官方 PR #75048（TLS General Dynamic / TLSDESC）尚未发布，自己打补丁重编工具链。

```sh
sh toolchain/build-go-tlsgd.sh          # → ~/.local/opt/go-ohos-tlsgd
```

**2. os.Args 为空**
c-shared 没有「程序名」，`os.Args` 长度 0；`spf13/pflag` 的包级 init 读 `os.Args[0]`
直接 panic。解法：`sources/ohosfix`，被 main 第一个导入，在 pflag 之前补上。

**3. panic 看不见**
Go 的 panic 写 fd 2，应用 stderr 不进 hilog。解法：dlopen 之前 `dup2` 到沙箱文件，
崩溃后下次启动由 ArkTS 读出来显示。

## 构建

```sh
# Go 侧（每次改 Go 代码）
export GOROOT=~/.local/opt/go-ohos-tlsgd
export PATH=$GOROOT/bin:$PATH
export GOPATH=~/.local/share/go-ohos
export CGO_ENABLED=1 GOOS=linux GOARCH=arm64
export CC=/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native/llvm/bin/aarch64-unknown-linux-ohos-clang
export CGO_CFLAGS="--target=aarch64-linux-ohos --sysroot=/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native/sysroot"
export CGO_LDFLAGS="$CGO_CFLAGS"
cd reference/AListLiteAndroid/AListLib/sources
F=/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native/sysroot
go build -buildmode=c-shared -ldflags="-s -w" -o ../../../../../hap/entry/libs/arm64-v8a/libopenlist.so ./ohoslib
```

```sh
# HAP
export DEVECO_SDK_HOME=/Applications/DevEco-Studio.app/Contents/sdk
export PATH="/Applications/DevEco-Studio.app/Contents/tools/node/bin:/Applications/DevEco-Studio.app/Contents/tools/ohpm/bin:/Applications/DevEco-Studio.app/Contents/tools/hvigor/bin:$PATH"
cd hap && hvigorw assembleHap --mode module -p product=default --no-daemon

# 装到设备（模拟器接受未签名包）
HDC=/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains/hdc
$HDC install -r entry/build/default/outputs/default/entry-default-unsigned.hap
$HDC shell aa start -a EntryAbility -b io.github.oplayer.harmony
```

## 还没验证的

- **后台常驻**：退到后台/锁屏后服务还在不在（这是 M4，也是这个方向真正的产品瓶颈）
- 存储挂载（本地存储只能挂沙箱；云盘驱动未逐个试）
- 首次启动的 admin 密码设置（OpenList v4 改成 Web 安装向导了）

## 许可证

本项目以 [AGPL-3.0](LICENSE) 发布。

应用内置并修改了以下项目，分别遵循各自的许可证：

- [OpenList](https://github.com/OpenListTeam/OpenList)：AGPL-3.0，源码及修改见 `reference/AListLiteAndroid/AListLib/sources/`
- [AListLiteAndroid](https://github.com/LeoHaoVIP/AListLiteAndroid)：AGPL-3.0，`ohoslib` 包装层基于其 `AListLib`
- [mpv](https://mpv.io) / [FFmpeg](https://ffmpeg.org)：`libmpv.so` 内含 FFmpeg，以 LGPL-3.0 方式编译
