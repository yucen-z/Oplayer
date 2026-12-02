<p align="center">
  <img src="hap/AppScope/resources/base/media/app_icon.png" width="96" alt="Oplayer">
</p>

<h1 align="center">Oplayer</h1>

<p align="center">HarmonyOS 网盘视频播放器，内置 OpenList</p>

<p align="center">
  <a href="https://github.com/yucen-z/Oplayer/releases/latest"><img src="https://img.shields.io/github/v/release/yucen-z/Oplayer" alt="Release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/yucen-z/Oplayer" alt="License"></a>
  <img src="https://img.shields.io/badge/HarmonyOS-6.1.1%20(API%2024)-black" alt="HarmonyOS 6.1.1">
</p>

Oplayer 把 [OpenList](https://github.com/OpenListTeam/OpenList) 服务端编译进应用，在手机上直接浏览、播放网盘里的视频，不需要另外部署服务器。

## 功能

- **内置 OpenList**：可使用 OpenList 支持的网盘驱动；服务只监听本机回环地址，内置网页版管理后台
- **两个播放引擎**：默认使用系统 AVPlayer 硬解；系统解不了的片源（如 E-AC3 / DTS 音轨）可切换到 mpv 兼容模式
- **字幕**：支持内封字幕轨、自动匹配同目录外挂字幕、从本地选择字幕文件，格式支持 SRT / ASS / SSA / WebVTT
- **追剧**：选集、按文件夹记忆的片头片尾跳过、播放记录续播
- **手势**：左右滑动调进度，左侧上下滑调亮度，右侧上下滑调音量，双击快进快退，长按倍速，锁屏防误触
- **预读加速**：多连接预读，减少高码率视频的缓冲
- 支持手机、平板与 2in1 设备

## 截图

以下截图采集自 HUAWEI MatePad Pro 真机（HarmonyOS 6.1.1）。旧版早期开发截图存档在 [`docs/dev-history/`](docs/dev-history/)。

<table>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/player.jpg" alt="全屏播放界面" /><br />
      <sub>全屏播放界面</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/files.jpg" alt="平板双栏文件浏览" /><br />
      <sub>平板双栏文件浏览</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/settings.jpg" alt="内核设置与诊断导出" /><br />
      <sub>内核设置与诊断导出</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/splash.jpg" alt="启动页" /><br />
      <sub>启动页（自动拉起本地 OpenList）</sub>
    </td>
  </tr>
</table>

## 安装

从 [Releases](https://github.com/yucen-z/Oplayer/releases/latest) 下载 `Oplayer-<版本>-unsigned.hap`。

HarmonyOS 真机只接受已签名的应用。Releases 中的安装包未签名，需要用下列任一方式签名并安装。

### 方式一：使用侧载工具（推荐）

使用 [小白调试助手（Auto-Installer）](https://github.com/likuai2010/auto-installer) 或 [DevEco Testing](https://developer.huawei.com/consumer/cn/deveco-testing/) 安装。这两个工具会用你的华为账号为安装包签名，再安装到手机，不需要配置开发环境。

1. 手机开启开发者模式，并在开发者选项中打开 USB 调试。
2. 用数据线连接电脑，在工具中登录华为账号。
3. 选择下载的 `.hap` 文件，按工具提示完成签名与安装。

> [!IMPORTANT]
> 华为的签名服务器屏蔽了非中国大陆的 IP 地址。在中国大陆以外签名时，需要使用中国大陆的网络。

> [!NOTE]
> 自签名安装的应用有有效期，到期后需要重新签名安装。完成[开发者实名认证](https://developer.huawei.com/consumer/cn/verified/enrollment)可以延长有效期。

### 方式二：从源码构建

1. 克隆本仓库，按[构建](#构建)一节编译 `libopenlist.so`。
2. 用 DevEco Studio 打开 `hap/` 目录。
3. 手机开启开发者模式与 USB 调试，连接电脑。
4. 打开 **File → Project Structure → Signing Configs**，登录华为账号，勾选 **Automatically generate signature**。
5. 点击 **Run**，DevEco Studio 会完成签名并安装到手机。

### 模拟器

模拟器可以直接安装未签名的包。在 [DevEco Studio](https://developer.huawei.com/consumer/cn/deveco-studio/) 的 Device Manager 中启动模拟器，将 `.hap` 文件拖入模拟器窗口，或使用命令行：

```sh
hdc install -r Oplayer-1.2.2-unsigned.hap
```

`hdc` 位于 DevEco Studio 安装目录下的 `sdk/default/openharmony/toolchains/`。

## 构建

### 环境要求

- macOS（Windows 见 [BUILD-WINDOWS.md](BUILD-WINDOWS.md)）
- DevEco Studio，含 HarmonyOS SDK 6.1.1（API 24）与 Native 组件
- 打过 TLS 补丁的 Go 工具链，编译方法见下一步

### 1. 编译 Go 工具链

Go 的 c-shared 产物使用 initial-exec TLS，HarmonyOS 的 musl 不允许 `dlopen` 加载这类库。Go 官方的修复 [golang/go#75048](https://github.com/golang/go/pull/75048) 尚未合并，需要打补丁编译工具链：

```sh
sh toolchain/build-go-tlsgd.sh    # 安装到 ~/.local/opt/go-ohos-tlsgd
```

### 2. 编译 libopenlist.so

`libopenlist.so` 约 158MB，超过 GitHub 单文件上限，没有放在仓库中。

```sh
SDK=/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native
export GOROOT=~/.local/opt/go-ohos-tlsgd
export PATH=$GOROOT/bin:$PATH
export CGO_ENABLED=1 GOOS=linux GOARCH=arm64
export CC=$SDK/llvm/bin/aarch64-unknown-linux-ohos-clang
export CGO_CFLAGS="--target=aarch64-linux-ohos --sysroot=$SDK/sysroot"
export CGO_LDFLAGS="$CGO_CFLAGS"

cd reference/AListLiteAndroid/AListLib/sources
go build -buildmode=c-shared -ldflags="-s -w" \
  -o ../../../../hap/entry/libs/arm64-v8a/libopenlist.so ./ohoslib
```

### 3. 打包 HAP

```sh
DEVECO=/Applications/DevEco-Studio.app/Contents
export DEVECO_SDK_HOME=$DEVECO/sdk
export PATH="$DEVECO/tools/node/bin:$DEVECO/tools/ohpm/bin:$DEVECO/tools/hvigor/bin:$PATH"

cd hap
hvigorw assembleHap --mode module -p product=default --no-daemon
```

产物位于 `hap/entry/build/default/outputs/default/`。

## 项目结构

```
hap/                         HarmonyOS 工程
  entry/src/main/ets/        ArkTS 界面与播放器
  entry/src/main/cpp/        NAPI 桥接：加载 libopenlist.so、mpv 渲染
  entry/libs/arm64-v8a/      预编译库（libmpv.so；libopenlist.so 需自行编译）
reference/                   OpenList 与 AListLiteAndroid 源码
  AListLiteAndroid/AListLib/sources/
    ohoslib/                 鸿蒙导出层：启停接口、预读代理
    ohosdns/                 进程内 DNS 解析
    ohosfix/                 c-shared 运行环境修正
toolchain/                   Go TLS 补丁与工具链构建脚本
probe/                       早期可行性验证用的探针
```

## 技术说明

在 HarmonyOS 应用里以 c-shared 方式运行 Go 服务端，需要解决三个问题：

| 问题 | 表现 | 解决方式 |
| --- | --- | --- |
| initial-exec TLS | `dlopen` 报 `initial-exec TLS resolves to dynamic definition` | 给 Go 工具链打 TLS General Dynamic 补丁 |
| `os.Args` 为空 | `spf13/pflag` 初始化时读取 `os.Args[0]`，触发 panic | `ohosfix` 包最先导入，提前补上 `os.Args` |
| panic 不进日志 | Go 的 panic 写入 fd 2，不进入 hilog | 加载前把 stderr 重定向到沙箱文件，下次启动时读出 |

完整的验证过程见 [PLAN.md](PLAN.md)。

## 已知问题

- 屏幕适配（按宽度切换单栏/双栏、全屏时自动横屏、横屏避开挖孔）已完成编码，尚未在手机、折叠屏和平板上实际验证，欢迎反馈问题
- 退到后台或锁屏后，内核服务可能被系统挂起
- 网盘驱动尚未逐个测试；本地存储只能挂载应用沙箱目录

## 作者

- [@yucen-z](https://github.com/yucen-z)
- [@Mantoujsxwc](https://github.com/Mantoujsxwc)

## 致谢

- [OpenList](https://github.com/OpenListTeam/OpenList)：网盘聚合服务端
- [AListLiteAndroid](https://github.com/LeoHaoVIP/AListLiteAndroid)：`ohoslib` 导出层基于其 `AListLib`
- [mpv](https://mpv.io) 与 [FFmpeg](https://ffmpeg.org)：兼容模式的播放引擎

## 许可证

本项目基于 [AGPL-3.0](LICENSE) 发布。内置的 OpenList 与 AListLiteAndroid 同样采用 AGPL-3.0；`libmpv.so` 中的 FFmpeg 以 LGPL-3.0 方式编译。

## 免责声明

本项目仅供学习与个人使用。通过本应用访问的内容由用户自行负责，请遵守所用网盘服务的使用条款与当地法律法规。
