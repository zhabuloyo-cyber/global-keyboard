# 全局键盘插件 - 怂皮花蛋
# 目标环境：Dopamine rootless / ElleKit / iOS 16.2
THEOS_PACKAGE_SCHEME = rootless

# 编译目标：iOS arm64，最低 iOS 12.0
# 用 14.5 SDK：theos/sdks 里最新带 Preferences.framework 的 SDK（设置面板需要）
TARGET := iphone:clang:14.5:12.0
TARGET_VERSION := 0.0.2

ARCHS := arm64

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

include $(THEOS_MAKE_PATH)/bundle.mk

# 安装 PreferenceLoader 入口 plist 到设置 App
internal-stage::
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences$(ECHO_END)
	$(ECHO_NOTHING)cp GlobalKeyboardPrefs.plist $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/GlobalKeyboardPrefs.plist$(ECHO_END)

after-install::
	install.exec "killall -9 SpringBoard"
