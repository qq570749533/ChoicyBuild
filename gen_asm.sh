#!/bin/sh
set -eu

# macOS/Xcode 环境提供 xcrun；本机 Linux 无 xcrun 时保留已就位的 gen.*.s
SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || true)"
if [ -z "$SDK_PATH" ]; then
	echo "no xcrun available, keeping existing gen.*.s"
	exit 0
fi

CFLAGS="-isysroot $SDK_PATH -miphoneos-version-min=8.0"

clang $CFLAGS -S -arch armv7  gen.c -o gen.armv7.s
clang $CFLAGS -S -arch arm64  gen.c -o gen.arm64.s
clang $CFLAGS -S -arch arm64e gen.c -o gen.arm64e.s -fno-ptrauth-abi-version
