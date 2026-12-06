# 全局键盘插件 - 怂皮花蛋
# 目标环境：Dopamine rootless / ElleKit / iOS 16.2
THEOS_PACKAGE_SCHEME = rootless

TARGET := com.songpihuadan.globalkb
TARGET_VERSION := 0.0.1

ARCHS := arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = GlobalKeyboard
GlobalKeyboard_FILES = Tweak.xm
GlobalKeyboard_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 SpringBoard"
