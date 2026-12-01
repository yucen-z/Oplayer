# 构建与验证

工程已经建好了（`hap/`），不依赖 IDE 也能构建——这条路已经跑通，产物 7.0MB。

## 命令行构建

```sh
export DEVECO_SDK_HOME=/Applications/DevEco-Studio.app/Contents/sdk
export PATH="/Applications/DevEco-Studio.app/Contents/tools/node/bin:/Applications/DevEco-Studio.app/Contents/tools/ohpm/bin:/Applications/DevEco-Studio.app/Contents/tools/hvigor/bin:$HOME/.local/opt/go/bin:$PATH"

cd ~/Desktop/vibe_coding/AListHarmonyOS/hap
ohpm install
hvigorw assembleHap --mode module -p product=default --no-daemon
```

产物：`hap/entry/build/default/outputs/default/entry-default-unsigned.hap`

内容是齐的：

```
libs/arm64-v8a/libhego.so        10 KB   ← NAPI 桥
libs/arm64-v8a/libhegoprobe.so   6.0 MB  ← Go 探针
libs/arm64-v8a/libc++_shared.so  1.2 MB
ets/modules.abc
```

## 改 Go 代码后

```sh
sh scripts/build-probe.sh                                   # 重编 .so
cp probe/libs/arm64-v8a/libhegoprobe.so hap/entry/libs/arm64-v8a/
```

## 装到真机

1. DevEco 打开 `hap/` 目录
2. **File > Project Structure > Signing Configs** → 勾 **Automatically generate signature**（要登录华为账号，会生成调试证书并绑设备）
3. 手机开发者模式 + USB 调试，Run

命令行装（签名后）：

```sh
/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains/hdc list targets
hdc install -r entry-default-signed.hap
```

## 跑起来之后：五个按钮按顺序点

| 步骤 | 期望 | 挂掉的含义 |
|---|---|---|
| diag | 显示 `go-probe/1.0` | dlopen 失败，dlerror 会显示在屏幕上 |
| add | `3` | C ABI 不通，符号名对不上 |
| ping | 非负 | goroutine 调度不下来 |
| startHttp | `0` | 沙箱禁止监听端口（整个方向作废） |
| readFile | `16` | 沙箱路径不对 |

## 已知坑（都是实际踩过的）

- `compatibleSdkVersion` 只能写 `"26.0.0"`，写成 `"26.0.0(26)"` 会报 `api version parameter is illegal`
- `buildOption.nativeLib.filter.select` 这个字段在 API 26 的 schema 里校验不过，**别写**；`externalNativeOptions.abiFilters` 够了
- 模板里的 `@ohos/hamock` 在 ohpm 仓库里已经拉不到，`devDependencies` 清空
- ArkTS 严格模式禁止无类型对象字面量：`[{ text, ok }]` 要写成显式标注类型的变量
- **diag 直接闪退**（不是返回错误，是进程没了）→ 加载期崩在 `_rt0_arm64_linux_lib`，musl emulated TLS，需要给 Go runtime 打补丁。这是本项目最大的技术风险
- 模拟器是 x86_64，只编了 arm64，模拟器跑不了这个 HAP——必须真机
