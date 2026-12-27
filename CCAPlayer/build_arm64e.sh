#!/usr/bin/env bash
# 用 Apple 原版 ld64 产出真正的 arm64e dylib + 设置面板 bundle
#
# 背景: 本机 clang 配套的 linker 是 LLVM lld，它不支持 arm64e pointer authentication
#       (LLVM PR #188378 至今未合入)，产不出 __auth_stubs / __auth_got，也产不出
#       arm64e 版本的 chained fixups。
#       此前把纯 arm64 产物谎报成 cpusubtype=2，dyld/libobjc 就会按 ptrauth 去校验
#       那些根本没签名的 ObjC 指针 -> 一加载就崩 -> 白苹果且完全没有日志。
# 解法: 用 Apple cctools 的 ld64 (tpoechtrager/cctools-port)，它原生支持 arm64e。
#
# 关于 cpusubtype 能力位:
#   Xcode 12+ 产出 0x80000002，Xcode 11 产出 0x00000002。
#   实测规律: arm64e(0x80000002) 进程同时接受 0x80000002 与 0x00000002 的模块。
#   所以保持 0x00000002 通吃性最好，ld64 那句 "incompatible arm64e ABI" 只是
#   在抱怨输入 .o 没带版本化 ABI 标记，源码里它只影响 Mach 头高位，
#   不参与任何重定位与 fixup 生成，可忽略。
set -e

ROOT=/workspace/CCAPlayer
SDK=/root/theos/sdks/iPhoneOS16.5.sdk
OUT=/tmp/arm64e
LD64=/usr/local/bin/ld
LOGOS=/root/theos/bin/logos.pl
PRIVFW="$SDK/System/Library/PrivateFrameworks"

mkdir -p "$OUT"
cd "$ROOT"

# ---------- 通用编译开关 ----------
# -mbranch-protection=pac-ret+b-key+leaf == Apple arm64e ABI:
#   用 B 密钥 + SP 上下文签名返回地址 -> pacibsp / retab
#   (默认的 pac-ret 得到的是 paciasp，A 密钥，那是错误的形式)
FLAGS=(
  -target arm64e-apple-ios16.0
  -isysroot "$SDK"
  -miphoneos-version-min=16.0
  -fobjc-arc -fobjc-weak -fblocks
  -Wno-everything
  -mbranch-protection=pac-ret+b-key+leaf
)

# ================= 1. 主 tweak dylib =================
echo "==> [1/5] Logos 预处理 Tweak.xm"
perl "$LOGOS" src/Tweak.xm > "$OUT/Tweak.mm"

echo "==> [2/5] 编译 arm64e 目标文件"
clang-18 "${FLAGS[@]}" -std=c++17 \
  -I source -I /root/theos/vendor/include -I /root/theos/include \
  -F /root/theos/vendor/lib \
  -c "$OUT/Tweak.mm" -o "$OUT/Tweak.o"

clang-18 "${FLAGS[@]}" \
  -I source -I /root/theos/vendor/include -I /root/theos/include \
  -c src/Shim.m -o "$OUT/Shim.o"

clang-18 "${FLAGS[@]}" -DCCA_BOOT_LOG_NAME='"boot-full.log"' -c src/Boot.m -o "$OUT/Boot.o"

# ---------- 3. 构造 libsubstrate 存根 (仅供链接期解析符号) ----------
# 运行时 dyld 会按 LC_LOAD_WEAK_DYLIB 里的 install_name 去找真正的库,
# 找不到就跳过, 符号为 nil, %ctor 里检测到会安全跳过 hook。
cat > "$OUT/substrate_stub.c" <<'EOS'
void MSHookMessageEx(void *a, void *b, void *c, void *d) {}
void MSHookFunction(void *a, void *b, void **c) {}
void MSFindSymbol(void *a, const char *b) {}
void MSGetImageName(void *a) {}
EOS
clang-18 -target arm64e-apple-ios16.0 -isysroot "$SDK" -miphoneos-version-min=16.0 \
  -Wno-everything -c "$OUT/substrate_stub.c" -o "$OUT/substrate_stub.o"
"$LD64" -arch arm64e -dylib -o "$OUT/libsubstrate.dylib" "$OUT/substrate_stub.o" \
  -syslibroot "$SDK" -lSystem -platform_version ios 16.0 16.5 \
  -install_name /var/jb/usr/lib/libsubstrate.dylib

echo "==> [3/5] Apple ld64 链接 dylib (arm64e)"
# Boot.o 必须排在最前! Mach-O 的 __mod_init_func 按链接顺序执行,
# 放前面的话一旦 Tweak 的 %ctor 崩溃就什么都记不下来了。
"$LD64" -arch arm64e -dylib \
  -o "$OUT/CCAPlayerReextract.dylib" \
  "$OUT/Boot.o" "$OUT/Tweak.o" "$OUT/Shim.o" \
  -syslibroot "$SDK" \
  -lobjc -lc++ -lSystem \
  -framework UIKit -framework Foundation -framework CoreFoundation \
  -framework QuartzCore -framework CoreGraphics -framework ImageIO \
  -framework AVFoundation \
  -platform_version ios 16.0 16.5 \
  -weak_library "$OUT/libsubstrate.dylib" \
  -install_name /var/jb/Library/MobileSubstrate/DynamicLibraries/CCAPlayerReextract.dylib

# 关键: clang-18 不生成 ObjC 类指针的认证重定位, 这里把 isa/superclass/bits
# 三个槽位的 chained fixup 从裸指针补成 PAC 认证指针 (否则 iOS 14+ 的 libobjc
# 会在 map_images 阶段鉴权失败 -> 白苹果且无任何日志)。
python3 "$ROOT/patch_objc_auth.py" "$OUT/CCAPlayerReextract.dylib"
# 参考插件 dylib 也有 ad-hoc 签名, 这里补上 (execSeg 已修正, 不会导致拒载)
python3 "$ROOT/sign_final.py" "$OUT/CCAPlayerReextract.dylib"

# ================= 2. 设置面板 bundle =================
echo "==> [4/5] 编译 + 链接设置面板 bundle (arm64e)"
clang-18 "${FLAGS[@]}" \
  -I /root/theos/vendor/include -I /root/theos/include \
  -F "$PRIVFW" \
  -c preferences/CCAPlayerReextractRootListController.m -o "$OUT/Prefs.o"

"$LD64" -arch arm64e -bundle \
  -o "$OUT/CCAPlayerReextractPrefs" \
  "$OUT/Prefs.o" \
  -syslibroot "$SDK" \
  -F "$PRIVFW" \
  -lobjc -lSystem \
  -framework Preferences -framework UIKit -framework Foundation -framework CoreFoundation \
  -platform_version ios 16.0 16.5

# bundle 链接完成后再修补 (顺序必须在其构建之后, 否则改的是旧文件)
python3 "$ROOT/patch_objc_auth.py" "$OUT/CCAPlayerReextractPrefs"
# 追加 ad-hoc 代码签名 (否则 Preferences 进程 dlopen 会拒载)
python3 "$ROOT/sign_final.py" "$OUT/CCAPlayerReextractPrefs"
echo "==> [5/5] 完成"
ls -la "$OUT/CCAPlayerReextract.dylib" "$OUT/CCAPlayerReextractPrefs"
