#!/bin/sh
# 免 brew / 免 dpkg-deb：从 theos staging 用 tar + 手写 ar 组装 deb。
# 供 macos-15-intel 入口使用（那边 brew 装 dpkg/ldid/make 太慢）。
# 签名在构建期由 TARGET_CODESIGN=codesign 完成（identifier 已正确），
# 这里不重签，只组装；签名失败在构建期即退出，不产未签名包。
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

STAGE=".theos/_"
[ -d "$STAGE" ] || { echo "缺少 ${STAGE}，先 make stage"; exit 1; }

PACKAGE=$(awk '/^Package:/{print $2; exit}' control)
VERSION=$(awk '/^Version:/{print $2; exit}' control)
ARCH=$(awk '/^Architecture:/{print $2; exit}' control)
ARCH=${ARCH:-iphoneos-arm64e}
PKG="${PACKAGE}_${VERSION}_${ARCH}.deb"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/root" "$WORK/pkg"
cp -R "$STAGE/." "$WORK/root/"

# 摊平 var/jb 前缀（rootless staging 带前缀；roothide 前缀为空，此步无操作）
if [ -d "$WORK/root/var/jb" ]; then
    (cd "$WORK/root/var/jb" && find . -mindepth 1 -maxdepth 1 -exec cp -R {} "$WORK/root/" \;)
    rm -rf "$WORK/root/var"
fi

# 载荷完整性：staging 布局变化时宁可失败也不发残包。
# 注意主 dylib 名带三个前导空格（Makefile internal-stage 改名，决定加载顺序）。
for required in \
    "Library/MobileSubstrate/DynamicLibraries/   Choicy.dylib" \
    "Library/MobileSubstrate/DynamicLibraries/   Choicy.plist" \
    "Library/MobileSubstrate/DynamicLibraries/ChoicySB.dylib" \
    "Library/PreferenceBundles/ChoicyPrefs.bundle/ChoicyPrefs" \
    "Library/PreferenceLoader/Preferences/ChoicyPrefs.plist"; do
    [ -f "$WORK/root/$required" ] || { echo "staging 缺少 $required"; exit 1; }
done

# control：以仓库 control 为准，统一架构与 Installed-Size
# （staging DEBIAN 里的 postinst/postrm 保留并确保可执行）
mkdir -p "$WORK/root/DEBIAN"
# theos stage 不带 layout/DEBIAN（那是 make package/dm.pl 的活），维护脚本
# 从仓库 layout/DEBIAN 补入，control 除外（下面以仓库 control 生成）。
if [ -d layout/DEBIAN ]; then
    for f in layout/DEBIAN/*; do
        [ -f "$f" ] || continue
        case "$(basename "$f")" in control) continue ;; esac
        cp "$f" "$WORK/root/DEBIAN/"
    done
fi
sed -e '/^Architecture:/d' -e '/^Installed-Size:/d' control > "$WORK/root/DEBIAN/control"
printf 'Architecture: %s\n' "$ARCH" >> "$WORK/root/DEBIAN/control"
printf 'Installed-Size: %s\n' "$(du -sk "$WORK/root" | cut -f1)" >> "$WORK/root/DEBIAN/control"
chmod 0755 "$WORK/root/DEBIAN"
chmod 0644 "$WORK/root/DEBIAN/control"
for script in postinst postrm preinst prerm; do
    if [ -f "$WORK/root/DEBIAN/$script" ]; then chmod 0755 "$WORK/root/DEBIAN/$script"; fi
done

if tar --version 2>/dev/null | grep -q 'GNU tar'; then
    TAR_OWN="--owner=0 --group=0"
else
    TAR_OWN="--uid 0 --gid 0"
fi
printf '2.0\n' > "$WORK/pkg/debian-binary"
(cd "$WORK/root/DEBIAN" && COPYFILE_DISABLE=1 tar $TAR_OWN --format=ustar -cJf "$WORK/pkg/control.tar.xz" .)
# data.tar：DEBIAN 以外的全部顶层条目（一般只有 Library）
ENTRIES=$(cd "$WORK/root" && ls -A | grep -v '^DEBIAN$')
[ -n "$ENTRIES" ] || { echo "staging 无载荷条目"; exit 1; }
(cd "$WORK/root" && COPYFILE_DISABLE=1 tar $TAR_OWN --format=ustar -cJf "$WORK/pkg/data.tar.xz" $ENTRIES)

mkdir -p packages
rm -f "packages/$PKG"
# 手写 ar 归档：macOS 的 ar 会写 BSD 扩展名，dpkg 不认
python3 - "$ROOT/packages/$PKG" "$WORK/pkg/debian-binary" "$WORK/pkg/control.tar.xz" "$WORK/pkg/data.tar.xz" <<'PY_AR'
import sys, os
out, members = sys.argv[1], sys.argv[2:]
with open(out, 'wb') as fp:
    fp.write(b'!<arch>\n')
    for path in members:
        data = open(path, 'rb').read()
        name = os.path.basename(path)
        header = ('%-16s%-12d%-6d%-6d%-8s%-10d`\n' % (name, 0, 0, 0, '100644', len(data))).encode()
        assert len(header) == 60, header
        fp.write(header)
        fp.write(data)
        if len(data) % 2:
            fp.write(b'\n')
PY_AR
echo "已生成 packages/$PKG"
