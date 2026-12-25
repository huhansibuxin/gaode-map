DEBUG = 0
FINALPACKAGE = 1

ARCHS = arm64 arm64e

# Share the SDK and deployment targets with the PreferenceBundle.
include HuGaodeMapBuild.mk
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = HuGaodeMap
HuGaodeMap_FILES = $(wildcard Hooks/*.xm Sources/*.m)
HuGaodeMap_CFLAGS = -fobjc-arc -I./Headers -I./Sources
HuGaodeMap_FRAMEWORKS = UIKit Foundation CoreFoundation CoreLocation
HuGaodeMap_LIBRARIES = substrate

# v1.0.2：CI 传 HGMAP_NO_LOG=1 编译 pure 版（日志与诊断字符串整段剥离）
ifeq ($(HGMAP_NO_LOG),1)
HuGaodeMap_CFLAGS += -DHGMAP_ENABLE_LOGS=0 -Wno-unused-function -Wno-unused-variable
endif

include $(THEOS_MAKE_PATH)/tweak.mk
