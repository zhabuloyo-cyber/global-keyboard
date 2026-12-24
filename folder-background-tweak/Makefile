# 自定义文件夹背景 - 怂皮花蛋
# 目标环境：Dopamine rootless / ElleKit / iOS 16.2
THEOS_PACKAGE_SCHEME = rootless

TARGET := iphone:clang:latest:12.0
TARGET_VERSION := 0.0.4

# SpringBoard 是 arm64e 进程；设置 App 也以 arm64e 加载 bundle，
# 编译 fat binary 同时带两种架构，避免 dlopen 报 incompatible architecture。
ARCHS := arm64 arm64e

include $(THEOS)/makefiles/common.mk

# ===== Tweak（注入 SpringBoard）=====
TWEAK_NAME = FolderBackground
FolderBackground_FILES = Tweak.xm
FolderBackground_CFLAGS = -fobjc-arc
FolderBackground_FRAMEWORKS = UIKit AVFoundation QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk

# ===== 素材属主修复守护进程 =====
TOOL_NAME = FBMediaDaemon
FBMediaDaemon_FILES = FBMediaDaemon.c
FBMediaDaemon_CFLAGS = -Wall -fblocks
FBMediaDaemon_INSTALL_PATH = /usr/bin

include $(THEOS_MAKE_PATH)/tool.mk

# ===== Preference Bundle（设置面板）=====
BUNDLE_NAME = FolderBackgroundPrefs
FolderBackgroundPrefs_FILES = FBPrefsRootListController.xm
FolderBackgroundPrefs_CFLAGS = -fobjc-arc
FolderBackgroundPrefs_FRAMEWORKS = UIKit Photos PhotosUI AVFoundation Preferences
# 显式给 ld 加 SDK 私有框架搜索路径（Preferences.framework 是私有框架）
FolderBackgroundPrefs_LDFLAGS += -F$(THEOS_SDK)/System/Library/Frameworks -F$(THEOS_SDK)/System/Library/PrivateFrameworks
# 安装到 PreferenceLoader 期望的路径
FolderBackgroundPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk

# 安装 PreferenceLoader 入口 plist 到设置 App
internal-stage::
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences$(ECHO_END)
	$(ECHO_NOTHING)cp FolderBackgroundPrefs.plist $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/FolderBackgroundPrefs.plist$(ECHO_END)
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/LaunchDaemons$(ECHO_END)
	$(ECHO_NOTHING)cp com.songpihuadan.folderbg.media.plist $(THEOS_STAGING_DIR)/Library/LaunchDaemons/com.songpihuadan.folderbg.media.plist$(ECHO_END)

# Theos 的 rootless scheme 会强制把包架构设成 iphoneos-arm64，
# 但这台设备重新越狱后 dpkg 架构是 iphoneos-arm64e，必须在 include 之后覆盖。
override THEOS_PACKAGE_ARCH = iphoneos-arm64e

after-install::
	install.exec "launchctl unload /Library/LaunchDaemons/com.songpihuadan.folderbg.media.plist 2>/dev/null || true"
	install.exec "launchctl load /Library/LaunchDaemons/com.songpihuadan.folderbg.media.plist"
	install.exec "killall -9 SpringBoard"
