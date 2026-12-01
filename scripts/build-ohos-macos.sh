#!/usr/bin/env bash
# 在 macOS 上重编 libopenlist.so 并重打 HAP。
#
# 与 scripts/build-ohos.sh（Windows 版）等价，只是把工具链路径换成 macOS 的。
#
# 前置准备（一次性）：
#   1. Xcode Command Line Tools
#        xcode-select --install
#   2. 基础 Go 1.27.3（必须和补丁版本一致）
#        curl -O https://go.dev/dl/go1.27.3.darwin-arm64.tar.gz   # Intel 用 darwin-amd64
#        mkdir -p ~/.local/opt && tar -C ~/.local/opt -xzf go1.27.3.darwin-arm64.tar.gz
#   3. 打 TLS-GD 补丁，重建工具链
#        sh toolchain/build-go-tlsgd.sh
#        → ~/.local/opt/go-ohos-tlsgd
#   4. DevEco Studio for Mac（含 HarmonyOS SDK，需要 native 目录）
#        默认 /Applications/DevEco-Studio.app
#
# 用法：bash scripts/build-ohos-macos.sh
#
# 注意：签名配置在 hap/build-profile.json5 里，Windows 版硬编码了
#   C:\Users\...\.ohos\config\*.cer 这类路径，在 macOS 上必须改用本机生成的
#   调试证书（DevEco Studio → File → Project Structure → Signing Configs
#   → 勾选 Automatically generate signature，登录华为账号即可）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/reference/AListLiteAndroid/AListLib/sources"
HAP="$ROOT/hap"

# ---------- 路径探测 ----------
# DevEco Studio：允许用 DEVECO 环境变量覆盖
DEVECO="${DEVECO:-/Applications/DevEco-Studio.app/Contents}"
SDK="$DEVECO/sdk/default/openharmony"
NATIVE="$SDK/native"

# 补丁版 Go：build-go-tlsgd.sh 的默认产物位置
GOROOT_OHOS="${GOROOT_OHOS:-$HOME/.local/opt/go-ohos-tlsgd}"

[ -x "$GOROOT_OHOS/bin/go" ] || {
  echo "缺少补丁版 Go：$GOROOT_OHOS"
  echo "先跑：sh toolchain/build-go-tlsgd.sh"
  exit 1
}
[ -d "$NATIVE/sysroot" ] || {
  echo "缺少 HarmonyOS SDK native：$NATIVE"
  echo "DevEco Studio 是否装在 $DEVECO ？可用 DEVECO=... 覆盖"
  exit 1
}

export GOROOT="$GOROOT_OHOS"
export PATH="$GOROOT/bin:$DEVECO/tools/node/bin:$DEVECO/tools/ohpm/bin:$DEVECO/tools/hvigor/bin:$PATH"
export DEVECO_SDK_HOME="$DEVECO/sdk"

# ---------- 交叉编译到 OHOS（musl / arm64）----------
# 在 macOS 上编 darwin 版 Go 没关系：GOOS=linux GOARCH=arm64 时，
# Go 只负责前端和链接驱动，真正的目标代码全由 OHOS 的 clang 出，
# 所以产物和 Windows 上编出来的是同一套 ABI。
export GOOS=linux GOARCH=arm64 CGO_ENABLED=1
export GOTOOLCHAIN=local GOFLAGS= GOPROXY="${GOPROXY:-https://goproxy.cn,direct}" GOSUMDB="${GOSUMDB:-sum.golang.google.cn}"

CC_BIN="$NATIVE/llvm/bin/clang"
[ -x "$CC_BIN" ] || { echo "找不到 clang：$CC_BIN"; exit 1; }

# Go 的 quoted.Split 只识别位于 token 首尾的引号，必须整段包裹整个参数
export CC="\"$CC_BIN\""
export CGO_CFLAGS="--target=aarch64-linux-ohos -D__MUSL__ \"--sysroot=$NATIVE/sysroot\""
export CGO_LDFLAGS="--target=aarch64-linux-ohos \"--sysroot=$NATIVE/sysroot\""

OUT_SO="$HAP/entry/libs/arm64-v8a/libopenlist.so"
echo "==> 编 libopenlist.so"
cd "$SRC"
go build -mod=readonly -buildmode=c-shared -ldflags="-s -w" \
  -o "$OUT_SO" ./ohoslib
# 清理 c-shared 附带的头文件，避免被打包进 HAP libs/arm64-v8a/
rm -f "${OUT_SO%.so}.h"
ls -lh "$OUT_SO"

echo "==> 校验 TLS 重定位（必须为 TLSDESC，严禁出现 TPREL）"
READELF="$NATIVE/llvm/bin/llvm-readelf"
[ -x "$READELF" ] || { echo "错误：缺少 $READELF，无法校验 TLS 重定位"; exit 1; }
TLS_RELOCS="$("$READELF" -r "$OUT_SO" 2>/dev/null | grep -i tls || true)"
printf '%s\n' "$TLS_RELOCS" | head -5
if printf '%s\n' "$TLS_RELOCS" | grep -qi 'TPREL'; then
  echo "错误：检测到 initial-exec TLS (TPREL)，请确认 GOROOT 指向补丁版 Go：$GOROOT_OHOS"
  exit 1
fi
if ! printf '%s\n' "$TLS_RELOCS" | grep -qi 'TLSDESC'; then
  echo "错误：未检测到预期的 TLSDESC 重定位，请检查编译产物"
  exit 1
fi

if [ "${SKIP_HAP:-0}" = "1" ]; then
  echo "==> SKIP_HAP=1，跳过 HAP 打包"
  exit 0
fi

BUILD_MODE="${BUILD_MODE:-debug}"
echo "==> 打 HAP (buildMode=$BUILD_MODE)"
cd "$HAP"
hvigorw assembleHap --mode module -p product=default -p buildMode="$BUILD_MODE" --no-daemon
ls -lh entry/build/default/outputs/default/*.hap
