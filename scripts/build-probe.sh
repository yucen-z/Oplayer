#!/bin/sh
# 编译 hego 探针为 HarmonyOS (arm64) 的 c-shared .so
# 用法: sh scripts/build-probe.sh   或   OHOS_NDK=/path/to/native sh scripts/build-probe.sh
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
NDK="${OHOS_NDK:-}"

if [ -z "$NDK" ]; then
  for c in \
    /Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native \
    /Applications/DevEco-Studio.app/Contents/sdk/HarmonyOS-NEXT-DB1/openharmony/native \
    "$HOME/Library/Huawei/Sdk/openharmony/native" \
    "$HOME/Library/OpenHarmony/Sdk/native"; do
    if [ -d "$c" ]; then NDK="$c"; break; fi
  done
fi

if [ ! -d "$NDK" ]; then
  echo "找不到 OHOS NDK。装完 DevEco 后手动指定："
  echo "  export OHOS_NDK=/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/native"
  exit 1
fi

CC_BIN="$NDK/llvm/bin/aarch64-unknown-linux-ohos-clang"
if [ ! -x "$CC_BIN" ]; then
  echo "找不到编译器: $CC_BIN"
  echo "列一下 llvm/bin 里带 ohos 的那几个："
  ls "$NDK/llvm/bin" 2>/dev/null | grep -i ohos || true
  exit 1
fi

SYSROOT="$NDK/sysroot"
export CGO_ENABLED=1 GOOS=linux GOARCH=arm64 CC="\"$CC_BIN\""
export CGO_CFLAGS="--target=aarch64-linux-ohos \"--sysroot=$SYSROOT\""
export CGO_LDFLAGS="--target=aarch64-linux-ohos \"--sysroot=$SYSROOT\""

OUT="$ROOT/probe/libs/arm64-v8a"
mkdir -p "$OUT"
cd "$ROOT/probe"
go build -buildmode=c-shared -ldflags="-s -w" -o "$OUT/libhegoprobe.so" .

echo
echo "产物: $OUT/libhegoprobe.so"
file "$OUT/libhegoprobe.so" 2>/dev/null || true
echo
echo "下一步：把这个 .so 丢进 HAP 的 libs/arm64-v8a/，NAPI 里 dlopen 后先调 HeGoAdd(1,2)。"
echo "如果 dlopen 直接崩在 _rt0_arm64_linux_lib —— 就是 musl emulated TLS，需要给 Go runtime 打补丁。"
