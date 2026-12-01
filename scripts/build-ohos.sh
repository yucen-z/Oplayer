#!/usr/bin/env bash
# 在 Windows 上重编 libopenlist.so 并重打 HAP。
#
# 依赖：
#   - 打过 TLS-GD 补丁的 Go：D:/tool/go-tlsgd-build/go（toolchain/build-go-tlsgd.sh 的 Windows 版产物）
#   - DevEco Studio：D:/tool/DevEco Studio（含 SDK / node / ohpm / hvigor）
#   - SDK native 的无空格联接：D:/ohsdk -> D:/tool/DevEco Studio/sdk/default/openharmony/native
#
# 用法：bash scripts/build-ohos.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/reference/AListLiteAndroid/AListLib/sources"
HAP="$ROOT/hap"
DEVECO="${DEVECO:-/d/tool/DevEco Studio}"
DEVECO_SDK_WIN="${DEVECO_SDK_WIN:-D:/tool/DevEco Studio/sdk}"
GOROOT_OHOS="${GOROOT_OHOS:-/d/tool/go-tlsgd-build/go}"
OHSDK="${OHSDK:-/d/ohsdk}"
OHSDK_WIN="${OHSDK_WIN:-D:/ohsdk}"

[ -x "$GOROOT_OHOS/bin/go.exe" ] || { echo "缺少补丁版 Go：$GOROOT_OHOS"; exit 1; }
[ -d "$OHSDK/sysroot" ] || { echo "缺少 $OHSDK 联接"; exit 1; }

export GOROOT="$GOROOT_OHOS"
export PATH="$GOROOT/bin:$DEVECO/tools/node:$DEVECO/tools/ohpm/bin:$DEVECO/tools/hvigor/bin:$PATH"
export DEVECO_SDK_HOME="$DEVECO_SDK_WIN"

# 交叉编译到 OHOS（musl / arm64）
export GOOS=linux GOARCH=arm64 CGO_ENABLED=1
export GOTOOLCHAIN=local GOFLAGS= GOPROXY="${GOPROXY:-https://goproxy.cn,direct}" GOSUMDB="${GOSUMDB:-sum.golang.google.cn}"
export CC="\"$OHSDK_WIN/llvm/bin/clang.exe\""
export CGO_CFLAGS="--target=aarch64-linux-ohos -D__MUSL__ \"--sysroot=$OHSDK_WIN/sysroot\""
export CGO_LDFLAGS="--target=aarch64-linux-ohos \"--sysroot=$OHSDK_WIN/sysroot\""

OUT_SO="$HAP/entry/libs/arm64-v8a/libopenlist.so"
echo "==> 编 libopenlist.so"
cd "$SRC"
go build -mod=readonly -buildmode=c-shared -ldflags="-s -w" \
  -o "$OUT_SO" ./ohoslib
rm -f "${OUT_SO%.so}.h"
ls -lh "$OUT_SO"

echo "==> 校验 TLS 重定位（必须为 TLSDESC，严禁出现 TPREL）"
READELF="$OHSDK/llvm/bin/llvm-readelf.exe"
[ -x "$READELF" ] || { echo "错误：缺少 $READELF"; exit 1; }
TLS_RELOCS="$("$READELF" -r "$OUT_SO" 2>/dev/null | grep -i tls || true)"
printf '%s\n' "$TLS_RELOCS" | head -3
if printf '%s\n' "$TLS_RELOCS" | grep -qi 'TPREL'; then
  echo "错误：检测到 initial-exec TLS (TPREL)"
  exit 1
fi
if ! printf '%s\n' "$TLS_RELOCS" | grep -qi 'TLSDESC'; then
  echo "错误：未检测到 TLSDESC 重定位"
  exit 1
fi

BUILD_MODE="${BUILD_MODE:-debug}"
echo "==> 打 HAP (buildMode=$BUILD_MODE)"
cd "$HAP"
hvigorw assembleHap --mode module -p product=default -p buildMode="$BUILD_MODE" --no-daemon
ls -lh entry/build/default/outputs/default/*.hap
