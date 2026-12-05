# ============================================================
#  高德 CarPlay 诊断 dylib · Theos 构建配置
#  纯 constructor 实现，无 %hook，不链接 CydiaSubstrate
# ============================================================

TARGET := iphone:clang:latest:14.0
ARCHS = arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AMapCarPlayDiag
AMapCarPlayDiag_FILES = Tweak.xm
AMapCarPlayDiag_FRAMEWORKS = UIKit Foundation
AMapCarPlayDiag_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/tweak.mk

# tweak.mk 默认会 += substrate；纯诊断版无 %hook，不需要它。
# 放在 include 之后用 = 覆盖，避免 LC_LOAD_DYLIB 引入 substrate 导致
# TrollStore 环境找不到库而崩溃。
AMapCarPlayDiag_LIBRARIES =
