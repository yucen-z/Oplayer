# 迁移到 macOS 编译

> 目标：在 Mac 上产出与 Windows 版 ABI 一致的 `libopenlist.so`，并打出可安装的 HAP。
>
> **说明**：本文的 Windows 侧流程是实测验证过的；macOS 侧路径和命令基于 DevEco Studio
> for Mac 的标准安装结构推断，脚本已按此写好，但**尚未在真机 Mac 上跑通**。
> 首次执行时如遇路径不符，请对照第 6 节排查。

---

## 1. 为什么不能直接用标准 Go

本项目产出的 `libopenlist.so` 是 `-buildmode=c-shared` 的库，由鸿蒙应用 `dlopen` 加载。
标准 Go 在非 glibc 系统（鸿蒙用 musl）上有两个致命问题：

| 问题 | 现象 |
|---|---|
| `.init_array` 里 argc/argv 是垃圾值 | 加载期崩在 `_rt0_arm64_linux_lib`，进程直接没了 |
| c-shared 用 initial-exec TLS | musl 拒绝 dlopen，报 `initial-exec TLS resolves to dynamic definition` |

官方修复在 [PR #75048](https://github.com/golang/go/pull/75048)（TLS General Dynamic + TLSDESC），
**至今未合入任何 release**。所以必须自行打补丁重建工具链。

补丁文件：`toolchain/pr75048-tls-gd.patch`
构建脚本：`toolchain/build-go-tlsgd.sh`（POSIX sh，macOS / Linux / Windows 通用）

---

## 2. 一次性准备

### 2.1 Xcode 命令行工具

```bash
xcode-select --install
sudo xcodebuild -license accept    # 首次可能需要
```

`make.bash` 需要 clang 编 Go runtime。

### 2.2 基础 Go 1.27.3（源码树）

**版本必须与补丁匹配**，当前基线是 `go1.27.3`。用其他版本会导致补丁 hunk 大面积失败。

```bash
# Apple Silicon
curl -O https://go.dev/dl/go1.27.3.darwin-arm64.tar.gz
# Intel Mac 用：go1.27.3.darwin-amd64.tar.gz

mkdir -p ~/.local/opt
tar -C ~/.local/opt -xzf go1.27.3.darwin-arm64.tar.gz
# → ~/.local/opt/go
```

`build-go-tlsgd.sh` 默认就找 `~/.local/opt/go`，装这里最省事。

### 2.3 打补丁、重建工具链

```bash
cd /path/to/AListHarmonyOS
sh toolchain/build-go-tlsgd.sh
```

输出到 `~/.local/opt/go-ohos-tlsgd`，耗时几分钟。

脚本里有一段"手工补齐 callbacks.go"的逻辑——1.27 的 `callbacks.go` 结构变了，
补丁对应 hunk 会失败并留 `.rej`，脚本会自动补上缺的几行，这是**正常现象**，不是错误。

验证：

```bash
~/.local/opt/go-ohos-tlsgd/bin/go version
# 期望：go version go1.27.3 darwin/arm64
```

> 显示 `darwin` 是对的。这个工具链只在宿主机上跑，目标是 linux/arm64，
> 目标代码全部由鸿蒙 SDK 的 clang 生成，所以产物 ABI 与 Windows 版一致。

### 2.4 DevEco Studio for Mac

从华为开发者官网下载 macOS 版，默认安装到 `/Applications/DevEco-Studio.app`。

需要的三块内容（都在 app 包内）：

```
/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native   ← clang + sysroot
/Applications/DevEco-Studio.app/Contents/tools/ohpm/bin                   ← 依赖管理
/Applications/DevEco-Studio.app/Contents/tools/hvigor/bin                 ← 构建
```

首次启动后需要在 SDK Manager 里确认 **native** 组件已安装（不是默认全装）。

---

## 3. 每次构建

```bash
cd /path/to/AListHarmonyOS
bash scripts/build-ohos-macos.sh
```

脚本做三件事：

1. `go build -buildmode=c-shared` 交叉编译到 `GOOS=linux GOARCH=arm64`
2. 用 `llvm-readelf` 校验 TLS 重定位类型
3. `hvigorw assembleHap` 打 HAP

**关键校验**：第 2 步的输出里，TLS 相关重定位应该是：

```
R_AARCH64_TLSDESC_*      ✅ 正确
R_AARCH64_TLS_TPREL64    ❌ 补丁没生效
```

如果看到 `TPREL64`，说明 Go 工具链没用上补丁版——检查 `GOROOT` 是否指向 `go-ohos-tlsgd`。

### 环境变量覆盖

脚本支持用环境变量改路径，不用改文件：

```bash
DEVECO=/Applications/DevEco-Studio-5.1.app/Contents \
GOROOT_OHOS=$HOME/dev/go-tlsgd \
  bash scripts/build-ohos-macos.sh
```

---

## 4. 签名配置（最容易卡住的一步）

`hap/build-profile.json5` 当前是这样：

```json
"material": {
  "certpath": "C:\\Users\\<你的用户名>\\.ohos\\config\\default_hap_xxx.cer",
  "keyPassword": "<DevEco 生成的加密密码>",
  "profile":  "C:\\Users\\<你的用户名>\\.ohos\\config\\default_hap_xxx.p7b",
  "storeFile": "C:\\Users\\<你的用户名>\\.ohos\\config\\default_hap_xxx.p12"
}
```

两个问题：

1. **路径是 Windows 绝对路径**，Mac 上不存在
2. **密码是 DevEco 加密的**，解密密钥绑定原机器的用户账户，复制到 Mac 解不开

### 解决：在 Mac 上重新生成

```
DevEco Studio → File → Project Structure → Project → Signing Configs
  ☑ Automatically generate signature
  → 登录华为开发者账号
  → Apply
```

生成后 `build-profile.json5` 会自动改成 Mac 的路径和本机加密的密码。

### 副作用：签名指纹变了

同一包名、不同签名，安装时会报：

```
error: signature verify failed, code: 9568289
```

处理：先卸载旧包再装。

```bash
hdc uninstall io.github.oplayer.harmony
hdc install entry-default-signed.hap
```

---

## 5. 首次构建前的依赖

Windows 上生成的缓存不能直接复用：

```bash
cd hap
ohpm install          # 重装 oh_modules
```

`.hvigor/`、`entry/build/` 这些都可以删掉让它重建。

> 打包迁移时已排除 `hap/entry/build`（780MB）和 `hap/oh_modules`。

---

## 6. 故障排查

| 现象 | 原因 | 处理 |
|---|---|---|
| `缺少 HarmonyOS SDK native` | SDK 没装 native 组件，或 DevEco 不在默认路径 | SDK Manager 装 native；用 `DEVECO=` 指定路径 |
| `找不到 clang: .../llvm/bin/clang` | native 目录结构不同 | `ls $DEVECO/sdk/default/openharmony/native/llvm/bin/` 确认实际名称 |
| `clang: error: no such file or directory: /Applications/DevEco-Studio.app/Contents/sdk/...` | 路径含空格被截断 | 检查 `CGO_CFLAGS` 里 `--sysroot` 是否带引号 |
| 链接报 `cannot find -lohsdk` 之类 | sysroot 指错 | 确认 `$NATIVE/sysroot` 存在且非空 |
| `go: cannot find GOROOT directory` | 补丁工具链路径不对 | `ls ~/.local/opt/go-ohos-tlsgd/bin/go` |
| 打补丁时大量 `.rej` | Go 版本不是 1.27.3 | 换成 1.27.3 重来 |
| `make.bash` 报找不到 C 编译器 | 没装 Xcode CLT | `xcode-select --install` |
| HAP 装上后闪退 | 产物 TLS 是 TPREL64 | 见第 3 节的 TLS 校验 |
| `signature verify failed` | 签名指纹与已装版本不同 | 卸载旧包再装 |
| `hvigorw: command not found` | hvigor 不在 PATH | 用 `$DEVECO/tools/hvigor/bin/hvigorw` 全路径 |

---

## 7. 迁移后自检清单

```bash
# 1. 工具链对
~/.local/opt/go-ohos-tlsgd/bin/go version        # go1.27.3 darwin/arm64

# 2. 产物 TLS 对
"$NATIVE/llvm/bin/llvm-readelf" -r hap/entry/libs/arm64-v8a/libopenlist.so \
  | grep -i tls                                   # 应为 TLSDESC

# 3. HAP 打得出来
ls -lh hap/entry/build/default/outputs/default/*.hap

# 4. 能装能跑
hdc install -r hap/entry/build/default/outputs/default/entry-default-signed.hap
hdc shell aa start -a EntryAbility -b io.github.oplayer.harmony
hdc shell "ps -ef | grep oplayer"               # 有进程
hdc shell "cat /proc/net/tcp | grep 147C"         # 5244 在监听
```

第 4 步通过后，播放一个视频确认预读正常（`curl http://127.0.0.1:5247/stream` 看吞吐）。

---

## 8. 已知差异

| 项 | Windows | macOS |
|---|---|---|
| SDK 无空格联接 | 需要手工建 `D:/ohsdk` | 不需要，脚本里给 `--sysroot` 加引号即可 |
| 可执行后缀 | `clang.exe` / `llvm-readelf.exe` | 无后缀 |
| 产物大小 | 约 157 MB | 预计接近（同一套 clang + 同样的 `-ldflags="-s -w"`） |
| 签名 | 已配置 | 需重新生成 |

产物大小、性能差异未实测。如果 Mac 版明显偏小或偏大，先检查 `-ldflags="-s -w"` 是否生效。
