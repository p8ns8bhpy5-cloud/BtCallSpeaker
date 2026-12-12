DEBUG = 0
FINALPACKAGE = 1

ARCHS = arm64 arm64e

# 与 PreferenceBundle 共享 SDK / 部署目标
include AxsBtCallSpeakerBuild.mk
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AxsBtCallSpeaker
AxsBtCallSpeaker_FILES = $(wildcard Hooks/*.xm Sources/*.m)
AxsBtCallSpeaker_CFLAGS = -fobjc-arc -I./Headers -I./Sources -Wno-unused-variable -Wno-unused-function -Wno-unused-const-variable -Wno-unused-parameter -Wno-deprecated-declarations
# CallKit 用于 CXCallObserver 第二路接通检测；AVFAudio 提供 AVAudioSession 路由/扬声器 API；
# CoreMotion 用于通话中摇一摇切换免提。
AxsBtCallSpeaker_FRAMEWORKS = UIKit Foundation CoreFoundation AVFoundation AVFAudio CoreMedia CoreGraphics QuartzCore CallKit CoreMotion

# NathanLR + ElleKit 进程内只有 libellekit，没有 CydiaSubstrate.framework。
# 本插件只用 %ctor 启动 + 运行时通知/公开 API，不引用 MSHookMessageEx，
# 因此不链接 CydiaSubstrate；-undefined dynamic_lookup 让个别系统符号在运行时解析。
AxsBtCallSpeaker_LDFLAGS = -undefined dynamic_lookup

# 打包路径：不设置 INSTALL_PATH，使用 roothide/theos 在 rootless scheme 下的默认目录
# var/jb/Library/MobileSubstrate/DynamicLibraries/（与 YinCamera/DualCam 真机验证一致）。
# 同名 filter plist 由 Theos 自动拷到 dylib 同目录。
include $(THEOS_MAKE_PATH)/tweak.mk

# 设置面板（PreferenceBundle）作为子工程一起构建。
SUBPROJECTS += AxsBtCallSpeakerPrefs
include $(THEOS_MAKE_PATH)/aggregate.mk
