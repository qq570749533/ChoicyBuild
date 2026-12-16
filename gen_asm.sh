#!/bin/sh
set -eu

# 本工程 ARCHS=arm64e，只生成 arm64e 汇编桩。
# macOS/Xcode 环境提供 xcrun；本机 Linux 无 xcrun 时保留已就位的 gen.*.s。
SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || true)"
if [ -z "$SDK_PATH" ]; then
	echo "no xcrun available, keeping existing gen.*.s"
	exit 0
fi

CFLAGS="-isysroot $SDK_PATH -miphoneos-version-min=15.0"

clang $CFLAGS -S -arch arm64e gen.c -o gen.arm64e.s -fno-ptrauth-abi-version
