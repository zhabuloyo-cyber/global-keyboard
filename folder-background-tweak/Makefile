# 自定义文件夹背景 - 怂皮花蛋
# 目标环境：Dopamine rootless / ElleKit / iOS 16.2
THEOS_PACKAGE_SCHEME = rootless
# 设备重新越狱后 dpkg 架构为 iphoneos-arm64e，包必须匹配
THEOS_PACKAGE_ARCH = iphoneos-arm64e

TARGET := iphone:clang:latest:12.0
TARGET_VERSION := 0.0.1

# SpringBoard 是 arm64e 进程，编译 fat binary 避免 incompatible architecture
ARCHS := arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FolderBackground
FolderBackground_FILES = Tweak.xm
FolderBackground_CFLAGS = -fobjc-arc
FolderBackground_FRAMEWORKS = UIKit AVFoundation QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 SpringBoard"
