#!/usr/bin/env bash
# 在 WSL + theos 里编译 CdnImporter.dylib（非越狱注入用的那块动态库）。
#
# 用法：
#   ./build-wsl.sh                 # release 构建（默认，产物小、可交付）
#   ./build-wsl.sh --debug         # debug 构建（带符号，排查崩溃时用）
#
# 可用环境变量覆盖：
#   SRC   源码目录（默认：本脚本上一级，即 ios/importer）
#   OUT   产物目录（默认：$PWD/out）
#   BUILD 中间构建目录（默认：mktemp -d）
#   THEOS theos 安装位置（默认：$HOME/theos）
#
# 前提：theos 已装好，且 $THEOS/toolchain/linux/iphone/bin/clang 存在。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${SRC:-$(cd "$SCRIPT_DIR/.." && pwd)}"
OUT="${OUT:-$PWD/out}"
THEOS="${THEOS:-$HOME/theos}"
MODE="release"
if [[ "${1:-}" == "--debug" ]]; then
  MODE="debug"
fi

CLANG="$THEOS/toolchain/linux/iphone/bin/clang"
if [[ ! -x "$CLANG" ]]; then
  echo "找不到 theos 工具链：$CLANG" >&2
  echo "先装 theos（https://theos.dev/docs/installation），或用 THEOS=/path/to/theos 指定。" >&2
  exit 1
fi
export THEOS
export PATH="$THEOS/toolchain/linux/iphone/bin:$THEOS/bin:$PATH"

if [[ ! -f "$SRC/CdnImporterEntry.m" ]]; then
  echo "源码目录看起来不对：$SRC（缺少 CdnImporterEntry.m）" >&2
  exit 1
fi

BUILD="${BUILD:-$(mktemp -d)}"
mkdir -p "$BUILD/src" "$OUT"
cp -f "$SRC"/*.h "$SRC"/*.m "$BUILD/src/"

cat > "$BUILD/Makefile" <<'MAKEFILE'
ARCHS = arm64
TARGET = iphone:clang:latest:14.0
include $(THEOS)/makefiles/common.mk

LIBRARY_NAME = CdnImporter
CdnImporter_FILES = $(wildcard src/*.m)
CdnImporter_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function -Isrc
CdnImporter_FRAMEWORKS = UIKit Foundation UniformTypeIdentifiers
# 非越狱注入：install name 必须是 @executable_path/Frameworks/<name>.dylib，
# 注入器会按它推导 IPA 里的条目名。注意要写成 -Wl,-install_name,...（带逗号），
# clang-11 不认裸的 -install_name,<path>。
CdnImporter_LDFLAGS = -Wl,-U,_objc_msgSend -lz -Wl,-install_name,@executable_path/Frameworks/CdnImporter.dylib
CdnImporter_INSTALL_PATH = /Library/MobileSubstrate/DynamicLibraries
include $(THEOS_MAKE_PATH)/library.mk
MAKEFILE

echo "==> 编译（$MODE）：$BUILD"
JOBS="$(nproc 2>/dev/null || echo 4)"
if [[ "$MODE" == "debug" ]]; then
  ( cd "$BUILD" && make -j"$JOBS" DEBUG=1 )
  ARTIFACT="$BUILD/.theos/obj/debug/CdnImporter.dylib"
else
  ( cd "$BUILD" && make -j"$JOBS" FINALPACKAGE=1 )
  ARTIFACT="$BUILD/.theos/obj/CdnImporter.dylib"
fi

if [[ ! -f "$ARTIFACT" ]]; then
  echo "没找到产物：$ARTIFACT" >&2
  find "$BUILD/.theos" -name '*.dylib' >&2 || true
  exit 1
fi

TARGET_PATH="$OUT/CdnImporter.dylib"
cp -f "$ARTIFACT" "$TARGET_PATH"
echo "==> 产物：$TARGET_PATH（$(wc -c < "$TARGET_PATH") 字节）"
echo "==> sha256：$(sha256sum "$TARGET_PATH" | cut -d' ' -f1)"
echo "==> 依赖："
otool -L "$TARGET_PATH" | sed 's/^/    /'
