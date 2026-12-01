#!/bin/sh
# 重建「能产出鸿蒙可加载 .so」的 Go 工具链
#
# 背景：Go 主线 c-shared 用 initial-exec TLS，musl 系（鸿蒙）拒绝 dlopen 进来的库使用它，
# 报 "initial-exec TLS resolves to dynamic definition"。官方修复在 PR #75048
# （TLS General Dynamic + TLSDESC），至今未合入 release。这里自己打补丁重编。
#
# 用法：sh toolchain/build-go-tlsgd.sh [基础 Go 安装目录]
# 产物：~/.local/opt/go-ohos-tlsgd

set -eu

BASE="${1:-$HOME/.local/opt/go}"
DEST="${2:-$HOME/.local/opt/go-ohos-tlsgd}"
HERE=$(cd "$(dirname "$0")" && pwd)

[ -x "$BASE/bin/go" ] || { echo "找不到基础 Go：$BASE/bin/go"; exit 1; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/go-tlsgd-build.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

echo "==> 复制源码树（$BASE）"
cp -R "$BASE" "$WORK/go"

echo "==> 打补丁"
cd "$WORK/go"
patch -p1 --forward --no-backup-if-mismatch < "$HERE/pr75048-tls-gd.patch" || true

# 1.27 的 callbacks.go 结构变了，这个 hunk 会失败，手工补齐
if [ -f src/runtime/cgo/callbacks.go.rej ]; then
  echo "==> 手工补齐 callbacks.go（1.27 结构调整）"
  cat >> src/runtime/cgo/callbacks.go <<'EOF'

//go:cgo_import_static x_cgo_isglibc
//go:linkname x_cgo_isglibc x_cgo_isglibc
//go:linkname _cgo_isglibc _cgo_isglibc
var x_cgo_isglibc byte
var _cgo_isglibc = &x_cgo_isglibc
EOF
  rm -f src/runtime/cgo/callbacks.go.rej
fi

# 除 callbacks.go 外若还有其他 .rej，说明补丁未完整生效，必须中止
REMAINING_REJ=$(find "$WORK/go" -name '*.rej' 2>/dev/null || true)
if [ -n "$REMAINING_REJ" ]; then
  echo "错误：补丁存在未处理的失败 hunk，请确认基础 Go 版本为 1.27.3："
  printf '%s\n' "$REMAINING_REJ"
  exit 1
fi

echo "==> 编译（几分钟）"
cd "$WORK/go/src"
GOROOT_BOOTSTRAP="$BASE" ./make.bash

echo "==> 安装到 $DEST"
DEST_PARENT=$(dirname "$DEST")
mkdir -p "$DEST_PARENT"
STAGE="$DEST.staging.$$"
rm -rf "$STAGE"
cd /
cp -R "$WORK/go" "$STAGE"
rm -rf "$DEST"
mv "$STAGE" "$DEST"

echo
echo "完成：$DEST/bin/go"
echo "验证："
echo "  cd probe && GOROOT=$DEST $DEST/bin/go build -buildmode=c-shared ..."
echo "  \$NDK/llvm/bin/llvm-readelf -r libhegoprobe.so | grep -i tls   # 应该是 R_AARCH64_TLSDESC"
