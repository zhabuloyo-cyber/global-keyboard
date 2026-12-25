# 灵动岛视频背景 - 怂皮花蛋
# 目标环境：Dopamine rootless / ElleKit / iOS 16.2
THEOS_PACKAGE_SCHEME = rootless

TARGET := iphone:clang:latest:14.0
TARGET_VERSION := 0.0.7

# SpringBoard 是 arm64e 进程；设置 App 也以 arm64e 加载 bundle，
# 编译 fat binary 同时带两种架构，避免 dlopen 报 incompatible architecture。
ARCHS := arm64 arm64e

include $(THEOS)/makefiles/common.mk

# ===== Tweak（注入 SpringBoard）=====
TWEAK_NAME = IslandBackground
IslandBackground_FILES = Tweak.xm
IslandBackground_CFLAGS = -fobjc-arc
IslandBackground_FRAMEWORKS = UIKit AVFoundation QuartzCore CoreMedia

include $(THEOS_MAKE_PATH)/tweak.mk

# ===== Preference Bundle（设置面板）=====
BUNDLE_NAME = IslandBackgroundPrefs
IslandBackgroundPrefs_FILES = DIPrefsRootListController.xm DIMediaPreviewController.xm
IslandBackgroundPrefs_CFLAGS = -fobjc-arc
IslandBackgroundPrefs_FRAMEWORKS = UIKit AVFoundation Preferences QuartzCore
# 显式给 ld 加 SDK 私有框架搜索路径（Preferences.framework 是私有框架）
IslandBackgroundPrefs_LDFLAGS += -F$(THEOS_SDK)/System/Library/Frameworks -F$(THEOS_SDK)/System/Library/PrivateFrameworks
# 安装到 PreferenceLoader 期望的路径
IslandBackgroundPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk

# 安装 PreferenceLoader 入口 plist 到设置 App
internal-stage::
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences$(ECHO_END)
	$(ECHO_NOTHING)cp IslandBackgroundPrefs.plist $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/IslandBackgroundPrefs.plist$(ECHO_END)
	$(ECHO_NOTHING)cp Resources/DIIcon*.png $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/$(ECHO_END)

# Theos 的 rootless scheme 会强制把包架构设成 iphoneos-arm64，
# 但这台设备重新越狱后 dpkg 架构是 iphoneos-arm64e，必须在 include 之后覆盖。
override THEOS_PACKAGE_ARCH = iphoneos-arm64e

after-install::
	install.exec "killall -9 SpringBoard"
