#!/usr/bin/env bash
# rootless (无根越狱, Dopamine / unc0ver rootless) 布局打包
#
# 与 roothide 的差别:
#   - 不需要 .roothidepatch
#   - Architecture 必须写 iphoneos-arm64  (不是 iphoneos-arm64e)
#     写 iphoneos-arm64e 会导致 dpkg/源索引报 "Identifier Mismatch" 而装不上;
#     arm64e 指的是二进制内部架构 (cpusubtype=2), 与包的 Architecture 字段无关。
#   - 不写 Depends (dpkg 的架构后缀补丁会给依赖名强加 :iphoneos-arm64e 后缀,
#     导致 firmware:iphoneos-arm64e 之类的依赖找不到 -> 声明了反而装不上)
#   - 路径用标准 /var/jb/... 前缀
set -e

VER=3.92
ROOT=/workspace/CCAPlayer
OUT=/tmp/arm64e
STAGE=/tmp/rootless/stage
PKG=com.local.ccaplayer.reextract

# ---- 打包前强制重新编译 ----
# 教训: 只改 preferences/*.m 而不重编, 打出来的包里还是旧二进制,
# 面板字号等改动不会生效。这里在打包前强制编译一次。
echo "==> 重新编译 dylib / 设置面板"
bash "$ROOT/build_arm64e.sh"

rm -rf "$STAGE"
mkdir -p "$STAGE/DEBIAN"
mkdir -p "$STAGE/var/jb/Library/MobileSubstrate/DynamicLibraries"
mkdir -p "$STAGE/var/jb/Library/PreferenceBundles/CCAPlayerReextractPrefs.bundle"
mkdir -p "$STAGE/var/jb/Library/PreferenceLoader/Preferences"

# ---- 注入 dylib ----
install -m 0755 "$OUT/CCAPlayerReextract.dylib" \
  "$STAGE/var/jb/Library/MobileSubstrate/DynamicLibraries/CCAPlayerReextract.dylib"
install -m 0644 "$ROOT/CCAPlayerReextract.plist" \
  "$STAGE/var/jb/Library/MobileSubstrate/DynamicLibraries/CCAPlayerReextract.plist"

# ---- 设置面板 ----
B="$STAGE/var/jb/Library/PreferenceBundles/CCAPlayerReextractPrefs.bundle"
install -m 0755 "$OUT/CCAPlayerReextractPrefs" "$B/CCAPlayerReextractPrefs"
# 主面板 + 5 个子页 plist
for r in "$ROOT"/preferences/Resources/*.plist "$ROOT"/preferences/Resources/*.png; do
  [ -f "$r" ] || continue
  install -m 0644 "$r" "$B/$(basename "$r")"
done
# 彩色圆角图标 (主面板每行一个)
mkdir -p "$B/icons"
cp -f "$ROOT/preferences/Resources/icons/"*.png "$B/icons/" 2>/dev/null || true

# 修正图标大小写: Info.plist 声明的是 Icon.png / Icon@2x.png / Icon@3x.png,
# 而资源文件是 icon.png(@2x/@3x)。iOS 文件系统大小写不敏感, 但为稳妥
# 这里额外补一份大写副本, 保证 CFBundleIconFiles 一定能命中。
if [ -f "$B/icon.png" ] && [ ! -f "$B/Icon.png" ]; then
  cp -f "$B/icon.png"   "$B/Icon.png"
  cp -f "$B/icon@2x.png" "$B/Icon@2x.png"
  cp -f "$B/icon@3x.png" "$B/Icon@3x.png"
fi

install -m 0644 "$ROOT/preferences/Resources/PreferenceLoader.plist" \
  "$STAGE/var/jb/Library/PreferenceLoader/Preferences/CCAPlayerReextract.plist"

# ---- control ----
# Architecture: iphoneos-arm64  (rootless 正确写法, 避免 Identifier Mismatch)
# 不写 Depends, 避免 dpkg 架构后缀补丁造成的依赖解析失败
cat > "$STAGE/DEBIAN/control" <<EOF
Package: $PKG
Name: 怂皮花蛋的播放器
Version: $VER
Architecture: iphoneos-arm64
Description: 怂皮花蛋的播放器（rootless）
Maintainer: 怂皮花蛋
Author: 怂皮花蛋
Section: Tweaks
EOF

# ---- postinst: 清理历史残留 + 修正权限 ----
cat > "$STAGE/DEBIAN/postinst" <<'EOF'
#!/bin/sh
JB="/var/jb"
[ -d "$JB" ] || JB=""

# 清理历史错误命名的旧 bundle
rm -rf "$JB/Library/PreferenceBundles/CCAPPlayerReextractPrefs.bundle" 2>/dev/null || true
rm -rf "$JB/Library/PreferenceBundles/CCAPlayerReextractPrefs.bundle.old" 2>/dev/null || true

# 确保 dylib 可执行
DL="$JB/Library/MobileSubstrate/DynamicLibraries/CCAPlayerReextract.dylib"
[ -f "$DL" ] && chmod 0755 "$DL" 2>/dev/null || true

exit 0
EOF
chmod 0755 "$STAGE/DEBIAN/postinst"

find "$STAGE" -name ".DS_Store" -delete 2>/dev/null || true

DEB="/workspace/系统播放器-v${VER}-rootless.deb"
dpkg-deb --root-owner-group -Zxz -b "$STAGE" "$DEB"

echo "==> 产出"
ls -la "$DEB"
echo
echo "==> control"
dpkg-deb -e "$DEB" /tmp/_ctl && cat /tmp/_ctl/control
echo
echo "==> 包内清单"
dpkg-deb -c "$DEB" | awk '{print $1, $6}'
