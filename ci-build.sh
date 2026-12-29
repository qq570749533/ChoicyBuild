#!/bin/bash
#
# Choicy CI 环境准备 + 打包入口（macOS runner）。
#
# 仓库内置 deps（roothide 头与 tbd、libsubstrate/libroot 桩、AltList 框架桩与
# 头、dm.pl、roothide scheme 模块）铺到 /opt/theos 对应搜索路径，再调用本工程
# build.sh 打包。环境准备参照已验证的 PullOver-X 方案，不在 CI 现场 clone 编译
# AltList / roothide-theos。
#
# Usage:
#   ./ci-build.sh [roothide|rootless]
#
set -euo pipefail

SCHEME="${1:-roothide}"
case "$SCHEME" in
  roothide|rootless) ;;
  *) echo "error: unknown scheme '$SCHEME' (use roothide|rootless)" >&2; exit 1 ;;
esac

project_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
cd "$project_dir"

# ---- 免 brew 工具链 -----------------------------------------------------------
# macos-15-intel 入口不装 brew：系统 make 构建、codesign 代 ldid 签名、
# scripts/pack-deb.sh 代 dpkg-deb 组装（tar + 手写 ar）。
command -v make codesign python3 >/dev/null || { echo "error: make/codesign/python3 missing" >&2; exit 1; }

# ---- Restore or install Theos ------------------------------------------------
if [ ! -d /opt/theos ]; then
  sudo mkdir -p /opt
  sudo chown -R "$USER" /opt
  git clone --depth=1 https://github.com/theos/theos.git /opt/theos
fi
export THEOS=/opt/theos

# ---- Logos submodule --------------------------------------------------------
# theos 浅克隆不递归初始化子模块，vendor/logos 为空会断 bin/logos.pl 符号
# 链接（.x 预处理报 No such file or directory / Error 127）。单独补齐 logos。
if [ ! -f /opt/theos/vendor/logos/bin/logos.pl ]; then
  rm -rf /opt/theos/vendor/logos
  git clone --depth=1 https://github.com/theos/logos.git /opt/theos/vendor/logos
fi

# ---- Supplementary headers (Preferences / rootless) -------------------------
if [ ! -f /opt/theos/vendor/include/substrate.h ] || \
   [ ! -f /opt/theos/vendor/include/Preferences/Preferences.h ]; then
  mkdir -p /opt/theos/vendor/include
  git clone --depth=1 https://github.com/theos/headers.git /tmp/theos-headers
  cp -R /tmp/theos-headers/. /opt/theos/vendor/include/
  rm -rf /opt/theos/vendor/include/.git
  rm -rf /tmp/theos-headers
fi

# Standalone substrate.h (theos/headers ships a broken symlink).
rm -f /opt/theos/vendor/include/substrate.h
printf '%s\n' \
  '#ifndef _SUBSTRATE_H' \
  '#define _SUBSTRATE_H' \
  '#include <objc/runtime.h>' \
  '#ifdef __cplusplus' \
  'extern "C" {' \
  '#endif' \
  'void MSHookMessageEx(Class _class, SEL sel, IMP imp, IMP *result);' \
  'void MSHookFunction(void *symbol, void *replace, void **result);' \
  '#ifdef __cplusplus' \
  '}' \
  '#endif' \
  '#endif' \
  > /opt/theos/vendor/include/substrate.h

# ---- Link stub tbds ----------------------------------------------------------
mkdir -p /opt/theos/vendor/lib/iphone/roothide \
         /opt/theos/vendor/lib/iphone/rootless \
         /opt/theos/lib/iphone/roothide \
         /opt/theos/lib/iphone/rootless

# theos checks for vendor/include/.git and vendor/lib/.git as submodule markers
# before-all. Shallow clone leaves them absent; create the markers so the check
# passes (headers/stubs are laid down manually above).
touch /opt/theos/vendor/include/.git /opt/theos/vendor/lib/.git

# libsubstrate.tbd — MSHookMessageEx / MSHookFunction.
cat > /opt/theos/vendor/lib/libsubstrate.tbd <<'TBD'
--- !tapi-tbd
tbd-version:     4
targets:         [ arm64-ios, arm64e-ios, armv7-ios, armv7s-ios ]
install-name:    '@loader_path/.jbroot/usr/lib/libsubstrate.dylib'
current-version: 0
compatibility-version: 0
exports:
  - targets:      [ arm64-ios, arm64e-ios, armv7-ios, armv7s-ios ]
    symbols:      [ _MSHookMessageEx, _MSHookFunction ]
...
TBD
for S in roothide rootless; do
  cp /opt/theos/vendor/lib/libsubstrate.tbd \
     /opt/theos/vendor/lib/iphone/$S/libsubstrate.tbd
done

# CydiaSubstrate.framework 桩 — logos tweak 按 framework 名 auto-link；
# 浅克隆的 theos 不带该 framework，需从 deps 铺到各 scheme 库路径，否则
# 报 "framework 'CydiaSubstrate' not found" 且 MSHookMessageEx undefined。
for S in roothide rootless; do
  mkdir -p /opt/theos/vendor/lib/iphone/$S/CydiaSubstrate.framework
  cp deps/substrate/CydiaSubstrate.framework/CydiaSubstrate.tbd \
     /opt/theos/vendor/lib/iphone/$S/CydiaSubstrate.framework/CydiaSubstrate.tbd
done

# libroothide.tbd — roothide scheme links -lroothide.
cp deps/roothide/roothide/libroothide.tbd \
   /opt/theos/vendor/lib/iphone/roothide/libroothide.tbd

# 上游 mainline theos 无条件给 iphone 链 -lroot（不认识 roothide）。在 roothide
# 搜索路径下再放一个 libroot.tbd 指向 libroothide 桩，使 -lroot 优先命中这里，
# 产物 LC_LOAD_DYLIB 记成 libroothide.dylib（真机 roothide 确定存在并导出 _jbroot），
# 而不是 rootless 桩的 /var/jb/.../libroot.dylib。
cp deps/roothide/roothide/libroothide.tbd \
   /opt/theos/vendor/lib/iphone/roothide/libroot.tbd

# libroot.tbd — rootless scheme links -lroot. Stub the same path-resolution
# symbols exported by libroothide so rootless builds link cleanly.
cat > /opt/theos/vendor/lib/libroot.tbd <<'TBD'
--- !tapi-tbd
tbd-version:     4
targets:         [ arm64-ios, arm64e-ios ]
install-name:    /var/jb/usr/lib/libroot.dylib
current-version: 0
compatibility-version: 0
exports:
  - targets:      [ arm64-ios, arm64e-ios ]
    symbols:      [ __Z6jbrootNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEEE,
                    __Z6jbrootP8NSString, __Z6rootfsNSt3__112basic_stringIcNS_11char_traitsIcEENS_9allocatorIcEEEE,
                    __Z6rootfsP8NSString, _jbrand, _jbroot, _jbroot_alloc, _jbrootat_alloc,
                    _rootfs, _rootfs_alloc ]
...
TBD
cp /opt/theos/vendor/lib/libroot.tbd \
   /opt/theos/vendor/lib/iphone/rootless/libroot.tbd

# ---- dm.pl packaging script (theos submodule, not cloned shallow) ------------
# bin/dm.pl in theos is a symlink into vendor/dm.pl/dm.pl; the shallow clone
# leaves that target empty, so the gmake package check reports "requires dm.pl".
mkdir -p /opt/theos/vendor/dm.pl
cp deps/dm.pl/dm.pl /opt/theos/vendor/dm.pl/dm.pl
chmod +x /opt/theos/vendor/dm.pl/dm.pl

# ---- roothide package scheme module -----------------------------------------
# Mainline theos ships no roothide scheme; install the bundled module so the
# gmake package step recognizes THEOS_PACKAGE_SCHEME=roothide.
mkdir -p /opt/theos/vendor/mod
cp -R deps/roothide-mod/roothide /opt/theos/vendor/mod/roothide

# ---- roothide headers ---------------------------------------------------------
mkdir -p /opt/theos/vendor/include/roothide
cp deps/roothide/roothide.h /opt/theos/vendor/include/roothide.h
cp deps/roothide/roothide/roothide.h \
   deps/roothide/roothide/stub.h \
   deps/roothide/roothide/module.modulemap \
   /opt/theos/vendor/include/roothide/

# ---- AltList framework stub + headers ----------------------------------------
# clang resolves <AltList/...h> through FRAMEWORK_SEARCH_PATHS and looks inside
# the framework's Headers/ dir, so headers live next to each scheme's tbd stub.
mkdir -p /opt/theos/lib/iphone/roothide/AltList.framework/Headers \
         /opt/theos/lib/iphone/rootless/AltList.framework/Headers
cp deps/altlist/roothide/AltList.framework/AltList.tbd \
   /opt/theos/lib/iphone/roothide/AltList.framework/AltList.tbd
cp deps/altlist/rootless/AltList.framework/AltList.tbd \
   /opt/theos/lib/iphone/rootless/AltList.framework/AltList.tbd
for S in roothide rootless; do
  cp deps/altlist/Headers/AltList/*.h \
     /opt/theos/lib/iphone/$S/AltList.framework/Headers/
done
# Vendor include fallback (header-search path, in addition to framework path).
mkdir -p /opt/theos/vendor/include/AltList
cp deps/altlist/Headers/AltList/*.h /opt/theos/vendor/include/AltList/

# ---- iOS 16.5 SDK ------------------------------------------------------------
mkdir -p /opt/theos/sdks
if [ ! -d /opt/theos/sdks/iPhoneOS16.5.sdk ]; then
  SDK_STAGE="$(mktemp -d)"
  trap 'rm -rf "$SDK_STAGE"' EXIT
  git clone --depth=1 --filter=blob:none --sparse https://github.com/theos/sdks.git "$SDK_STAGE/sdks"
  git -C "$SDK_STAGE/sdks" sparse-checkout set iPhoneOS16.5.sdk
  cp -R "$SDK_STAGE/sdks/iPhoneOS16.5.sdk" /opt/theos/sdks/
fi

# ---- Sanity check -------------------------------------------------------------
ls /opt/theos/vendor/include/substrate.h \
   /opt/theos/vendor/include/Preferences/Preferences.h \
   /opt/theos/vendor/lib/iphone/roothide/libsubstrate.tbd \
   /opt/theos/vendor/lib/iphone/rootless/libsubstrate.tbd
ls /opt/theos/vendor/lib/iphone/roothide/libroothide.tbd \
   /opt/theos/vendor/lib/iphone/rootless/libroot.tbd
ls /opt/theos/lib/iphone/roothide/AltList.framework/AltList.tbd \
   /opt/theos/lib/iphone/rootless/AltList.framework/AltList.tbd
ls /opt/theos/lib/iphone/roothide/AltList.framework/Headers/ATLApplicationListSubcontrollerController.h

# ---- Build (stage + pack-deb, 免 dpkg-deb) -------------------------------------
# 与 build.sh 的 roothide 分支等价，只是 make package（需 dpkg-deb/ldid）
# 换成 make stage + scripts/pack-deb.sh；本地 build.sh 保持原样。
if [ -f gen_asm.sh ]; then
  printf '\nGenerating assembly stubs\n'
  sh gen_asm.sh
fi
printf '\nBuilding %s\n' "$SCHEME"
make clean THEOS_PACKAGE_SCHEME="$SCHEME"
make stage THEOS_PACKAGE_SCHEME="$SCHEME" FINALPACKAGE=1 \
  TARGET_CODESIGN=codesign "TARGET_CODESIGN_FLAGS=-f -s -"
sh scripts/pack-deb.sh
ls -l packages/
