# 全局键盘插件 - 怂皮花蛋
# 目标环境：Dopamine rootless / ElleKit / iOS 16.2
THEOS_PACKAGE_SCHEME = rootless

# 编译目标：iOS arm64，最低 iOS 12.0
TARGET := iphone:clang:latest:12.0
TARGET_VERSION := 0.0.2

# 设备是 arm64e：设置 App 以 arm64e 加载 bundle，第三方 App 注入需 arm64，
# 所以编译成 fat binary 同时带两种架构，避免 dlopen 报 incompatible architecture。
ARCHS := arm64 arm64e

include $(THEOS)/makefiles/common.mk

# ===== Tweak（注入各 App）=====
TWEAK_NAME = GlobalKeyboard
GlobalKeyboard_FILES = Tweak.xm KeyboardVideoBG.xm
GlobalKeyboard_CFLAGS = -fobjc-arc
GlobalKeyboard_FRAMEWORKS = UIKit AVFoundation QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk

# ===== Preference Bundle（设置面板）=====
BUNDLE_NAME = GlobalKeyboardPrefs
GlobalKeyboardPrefs_FILES = GKPrefsRootListController.xm
GlobalKeyboardPrefs_CFLAGS = -fobjc-arc
GlobalKeyboardPrefs_FRAMEWORKS = UIKit Photos PhotosUI AVFoundation Preferences
# 显式给 ld 加 SDK 私有框架搜索路径
GlobalKeyboardPrefs_LDFLAGS += -F$(THEOS_SDK)/System/Library/Frameworks -F$(THEOS_SDK)/System/Library/PrivateFrameworks
# 安装到 PreferenceLoader 期望的路径
GlobalKeyboardPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk

# 安装 PreferenceLoader 入口 plist 到设置 App
internal-stage::
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences$(ECHO_END)
	$(ECHO_NOTHING)cp GlobalKeyboardPrefs.plist $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/GlobalKeyboardPrefs.plist$(ECHO_END)

after-install::
	install.exec "killall -9 SpringBoard"
