# simNote 自动化练手 Tweak (Theos)
# 目标：注入 simNote 进程内，演示 截图 -> Vision OCR -> 匹配文字 -> 触发点击
# 编译：make package   （需要已配置 Theos 环境）
# 注入：用 TrollFools 把编译出的 .dylib 注入 simNote

TARGET = iphone:clang:15.5:13.0
ARCHS = arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = simnote_automation
simnote_automation_FILES = Tweak.xm
simnote_automation_FRAMEWORKS = UIKit Foundation Vision
simnote_automation_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/tweak.mk
