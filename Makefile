# 全局键盘插件 - 怂皮花蛋
# 目标环境：Dopamine rootless / ElleKit / iOS 16.2
THEOS_PACKAGE_SCHEME = rootless

# 编译目标：iOS arm64，最低 iOS 12.0
TARGET := iphone:clang:latest:12.0
TARGET_VERSION := 0.0.1

ARCHS := arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = GlobalKeyboard
GlobalKeyboard_FILES = Tweak.xm KeyboardAnimation.xm KeyboardVideoBG.xm
GlobalKeyboard_CFLAGS = -fobjc-arc
GlobalKeyboard_FRAMEWORKS = UIKit AVFoundation Photos QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 SpringBoard"
