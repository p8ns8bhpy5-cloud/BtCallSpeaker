include ../AxsBtCallSpeakerBuild.mk
include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = AxsBtCallSpeakerPrefs
AxsBtCallSpeakerPrefs_FILES = $(wildcard *.m)
AxsBtCallSpeakerPrefs_CFLAGS = -fobjc-arc -I../Sources -I../Headers -Wno-unused-variable -Wno-unused-function -Wno-unused-const-variable -Wno-unused-parameter -Wno-deprecated-declarations
AxsBtCallSpeakerPrefs_FRAMEWORKS = UIKit Foundation CoreFoundation
AxsBtCallSpeakerPrefs_PRIVATE_FRAMEWORKS = Preferences
AxsBtCallSpeakerPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk
