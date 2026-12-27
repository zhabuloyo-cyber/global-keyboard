#!/bin/bash
# CCAPlayer 3.92 rootless arm64e build for GitHub macOS runner.
set -euxo pipefail
cd "$(dirname "$0")"
exec > >(tee build.log) 2>&1
echo "THEOS=$THEOS THEOS_SDK=$THEOS_SDK"
SDK="${THEOS_SDK:-$THEOS/sdks/iPhoneOS16.5.sdk}"
test -d "$SDK"
SDKDIR="$(dirname "$SDK")"
SRC="$SDKDIR/iPhoneOS14.5.sdk/System/Library/PrivateFrameworks/Preferences.framework"
mkdir -p "$SDK/System/Library/Frameworks" "$SDK/System/Library/PrivateFrameworks"
if test -d "$SRC"; then
  cp -R "$SRC" "$SDK/System/Library/PrivateFrameworks/" 2>/dev/null || true
  cp -R "$SRC" "$SDK/System/Library/Frameworks/" 2>/dev/null || true
fi
brew install dpkg ldid || true

rm -rf build stage ../packages
mkdir -p build ../packages stage/DEBIAN \
  stage/var/jb/Library/MobileSubstrate/DynamicLibraries \
  stage/var/jb/Library/PreferenceBundles/CCAPlayerReextractPrefs.bundle/icons \
  stage/var/jb/Library/PreferenceLoader/Preferences

LOGOS="$THEOS/bin/logos.pl"
test -f "$LOGOS"
perl "$LOGOS" src/Tweak.xm > build/Tweak.mm

FLAGS=(-arch arm64e -isysroot "$SDK" -miphoneos-version-min=16.0
       -fobjc-arc -fobjc-weak -fblocks -Wno-everything
       -I"$THEOS/vendor/include" -I"$THEOS/include" -Isource -F"$THEOS/vendor/lib")
FW=(-framework UIKit -framework Foundation -framework CoreFoundation -framework QuartzCore
    -framework CoreGraphics -framework ImageIO -framework AVFoundation)
PRIV="$SDK/System/Library/PrivateFrameworks"

xcrun clang++ "${FLAGS[@]}" -std=c++17 -c build/Tweak.mm -o build/Tweak.o
xcrun clang "${FLAGS[@]}" -c src/Shim.m -o build/Shim.o
xcrun clang "${FLAGS[@]}" -DCCA_BOOT_LOG_NAME='"boot-full.log"' -c src/Boot.m -o build/Boot.o
xcrun clang++ "${FLAGS[@]}" -dynamiclib build/Boot.o build/Tweak.o build/Shim.o \
  -Wl,-undefined,dynamic_lookup "${FW[@]}" \
  -Wl,-install_name,/var/jb/Library/MobileSubstrate/DynamicLibraries/CCAPlayerReextract.dylib \
  -o build/CCAPlayerReextract.dylib

xcrun clang "${FLAGS[@]}" -F"$PRIV" -c preferences/CCAPlayerReextractRootListController.m -o build/Prefs.o
xcrun clang "${FLAGS[@]}" -bundle build/Prefs.o -F"$PRIV" -Wl,-undefined,dynamic_lookup \
  -framework Preferences "${FW[@]}" -o build/CCAPlayerReextractPrefs

codesign --force --sign - build/CCAPlayerReextract.dylib
codesign --force --sign - build/CCAPlayerReextractPrefs

D=stage/var/jb/Library/MobileSubstrate/DynamicLibraries
install -m 0755 build/CCAPlayerReextract.dylib "$D/CCAPlayerReextract.dylib"
install -m 0644 CCAPlayerReextract.plist "$D/CCAPlayerReextract.plist"
B=stage/var/jb/Library/PreferenceBundles/CCAPlayerReextractPrefs.bundle
install -m 0755 build/CCAPlayerReextractPrefs "$B/CCAPlayerReextractPrefs"
cp preferences/Resources/*.plist preferences/Resources/*.png "$B/"
cp preferences/Resources/icons/*.png "$B/icons/"
# macOS 的文件系统默认大小写不敏感，icon.png 与 Icon.png 是同一文件；忽略该告警
cp "$B/icon.png" "$B/Icon.png" 2>/dev/null || true
cp "$B/icon@2x.png" "$B/Icon@2x.png" 2>/dev/null || true
cp "$B/icon@3x.png" "$B/Icon@3x.png" 2>/dev/null || true
install -m 0644 preferences/Resources/PreferenceLoader.plist \
  stage/var/jb/Library/PreferenceLoader/Preferences/CCAPlayerReextract.plist

cat > stage/DEBIAN/control <<'EOF'
Package: com.local.ccaplayer.reextract
Name: 怂皮花蛋的播放器
Version: 3.92
Architecture: iphoneos-arm64e
Description: 怂皮花蛋的播放器（rootless arm64e）
Maintainer: 怂皮花蛋
Author: 怂皮花蛋
Section: Tweaks
EOF
cat > stage/DEBIAN/postinst <<'EOF'
#!/bin/sh
chmod 0755 /var/jb/Library/MobileSubstrate/DynamicLibraries/CCAPlayerReextract.dylib 2>/dev/null || true
exit 0
EOF
chmod 0755 stage/DEBIAN/postinst
dpkg-deb --root-owner-group -Zgzip -b stage ../packages/CCAPlayer-3.92-rootless-arm64e.deb
echo '=== control ==='; dpkg-deb -I ../packages/*.deb | head -20
echo '=== binaries ==='; file build/CCAPlayerReextract.dylib build/CCAPlayerReextractPrefs
echo '=== deb ==='; ls -la ../packages/
