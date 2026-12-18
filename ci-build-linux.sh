#!/bin/bash
#
# Choicy Linux CI 构建入口（ubuntu-latest）。
#
# 与 ci-build.sh 铺的桩完全一致，只把工具链安装换成 apt + Procursus ldid；
# Linux 上 theos 编出的是旧 ABI arm64e（cpusubtype 0x2），在 RootHide/ellekit
# 里由 OldABI 兼容层接管，装在 16.5 上可用。
#
set -euo pipefail

SCHEME="${1:-roothide}"
case "$SCHEME" in
  roothide|rootless) ;;
  *) echo "error: unknown scheme '$SCHEME'" >&2; exit 1 ;;
esac

project_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
cd "$project_dir"

# ---- 工具链（Linux） ---------------------------------------------------------
sudo apt-get update -qq
sudo apt-get install -y -qq make clang lld llvm dpkg xz-utils libplist-utils curl >/dev/null
# Procursus ldid：给 arm64e dylib 做 ad-hoc 签名
curl -sL https://github.com/ProcursusTeam/ldid/releases/latest/download/ldid_linux_x86_64 -o /tmp/ldid
chmod +x /tmp/ldid && sudo mv /tmp/ldid /usr/local/bin/ldid
# GNU strip 不认 Mach-O，让 strip 指向 LLVM 的版本
sudo ln -sf "$(command -v llvm-strip-18 || command -v llvm-strip)" /usr/local/bin/strip
ldid -h >/dev/null 2>&1 || true
strip --version | head -1

# ---- Restore or install Theos ------------------------------------------------
if [ ! -d /opt/theos ]; then
  sudo mkdir -p /opt
  sudo chown -R "$USER" /opt
  git clone --depth=1 https://github.com/theos/theos.git /opt/theos
fi
export THEOS=/opt/theos

# ---- Linux 工具链落位 --------------------------------------------------------
# theos 的 Linux 规则固定从 toolchain/linux/iphone/bin 取编译器，
# 浅克隆里没有这个子模块，这里把系统 clang/llvm 链接进去。
TC=/opt/theos/toolchain/linux/iphone/bin
mkdir -p "$TC"
ln -sf "$(command -v clang)" "$TC/clang"
ln -sf "$(command -v clang++)" "$TC/clang++" 2>/dev/null || ln -sf "$(command -v clang)" "$TC/clang++"
ln -sf "$(command -v ld64.lld)" "$TC/ld64.lld"
ln -sf "$(command -v ld64.lld)" "$TC/ld"
ln -sf "$(command -v llvm-strip-18 || command -v llvm-strip)" "$TC/strip"
ln -sf "$(command -v /usr/local/bin/ldid)" "$TC/ldid"
ln -sf "$(command -v llvm-nm-18 || command -v llvm-nm)" "$TC/nm"
ln -sf "$(command -v llvm-objdump-18 || command -v llvm-objdump)" "$TC/objdump"
ln -sf "$(command -v llvm-ar-18 || command -v llvm-ar)" "$TC/ar"
ln -sf "$(command -v llvm-ranlib-18 || command -v llvm-ranlib)" "$TC/ranlib"
ls "$TC"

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

# ---- Build --------------------------------------------------------------------
sh build.sh "$SCHEME"
