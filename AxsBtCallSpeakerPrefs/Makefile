include ../AxsBtCallSpeakerBuild.mk
include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = AxsBtCallSpeakerPrefs
# 面板自身 .m + 复用 Sources 下的锁屏密码加密实现（仅依赖 Foundation/UIKit/CommonCrypto，无其他 Sources 依赖）。
AxsBtCallSpeakerPrefs_FILES = $(wildcard *.m) ../Sources/AxsBtCallSpeakerPasscodeCrypto.m
AxsBtCallSpeakerPrefs_CFLAGS = -fobjc-arc -I../Sources -I../Headers -Wno-unused-variable -Wno-unused-function -Wno-unused-const-variable -Wno-unused-parameter -Wno-deprecated-declarations
AxsBtCallSpeakerPrefs_FRAMEWORKS = UIKit Foundation CoreFoundation
AxsBtCallSpeakerPrefs_PRIVATE_FRAMEWORKS = Preferences
AxsBtCallSpeakerPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk
