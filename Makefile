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
AxsBtCallSpeaker_FRAMEWORKS = UIKit Foundation CoreFoundation AVFoundation AVFAudio CoreMedia CoreGraphics QuartzCore CallKit

# NathanLR + ElleKit 进程内只有 libellekit，没有 CydiaSubstrate.framework。
# 本插件只用 %ctor 启动 + 运行时通知/公开 API，不引用 MSHookMessageEx，
# 因此不链接 CydiaSubstrate；-undefined dynamic_lookup 让个别系统符号在运行时解析。
AxsBtCallSpeaker_LDFLAGS = -undefined dynamic_lookup

# 微信前台通话诊断/路由 target：只注入 com.tencent.xin，与主 dylib 同 deb 共存。
# 1.7.0-beta 阶段仅只读诊断（不 hook、不切路由），正式版再在此 target 内实现强制路由。
WX_TWEAK_NAME = AxsBtCallSpeakerWX
# 诊断器直接用 Preferences.h 的 static inline 读偏好，不编译 Config.m，避免与主 target 重复符号。
AxsBtCallSpeakerWX_FILES = $(wildcard WXHooks/*.xm WXSources/*.m)
AxsBtCallSpeakerWX_CFLAGS = -fobjc-arc -I./Headers -I./Sources -I./WXSources -Wno-unused-variable -Wno-unused-function -Wno-unused-const-variable -Wno-unused-parameter -Wno-deprecated-declarations
# AVFAudio 提供 AVAudioSession 路由枚举；MediaPlayer 为私有 MPAVRoutingController（运行时 NSClassFromString，不链接）。
AxsBtCallSpeakerWX_FRAMEWORKS = UIKit Foundation CoreFoundation AVFoundation AVFAudio CoreMedia CoreGraphics QuartzCore
AxsBtCallSpeakerWX_LDFLAGS = -undefined dynamic_lookup

# 打包路径：不设置 INSTALL_PATH，使用 roothide/theos 在 rootless scheme 下的默认目录
# var/jb/Library/MobileSubstrate/DynamicLibraries/（与 YinCamera/DualCam 真机验证一致）。
# 同名 filter plist 由 Theos 自动拷到 dylib 同目录。
include $(THEOS_MAKE_PATH)/tweak.mk

# 设置面板（PreferenceBundle）作为子工程一起构建。
SUBPROJECTS += AxsBtCallSpeakerPrefs
include $(THEOS_MAKE_PATH)/aggregate.mk
