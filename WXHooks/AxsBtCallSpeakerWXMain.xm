// =============================================================================
//  AxsBtCallSpeakerWXMain.xm — 微信前台通话路由诊断版入口（1.7.0-beta）
//
//  仅注入 com.tencent.xin。本文件只用 %ctor 启动只读诊断器，不使用 %hook、
//  不调用任何路由切换 API，因此不改变微信行为、不引用 CydiaSubstrate，
//  可在仅有 libellekit 的 NathanLR + ElleKit 环境正常注入。
//
//  诊断器把微信通话期间的 AVAudioSession / MPAVRoutingController / 微信 VoIP
//  私有类信息追加写入与主 dylib 同一个 BtCallSpeaker.log，供正式版定位路由链路。
// =============================================================================

#import <UIKit/UIKit.h>
#import "AxsBtCallSpeakerWXDiagnostic.h"

%ctor {
    @autoreleasepool {
        @try {
            [AxsBtCallSpeakerWXDiagnostic shared];
            [[AxsBtCallSpeakerWXDiagnostic shared] axs_start];
        } @catch (__unused NSException *e) {}
    }
}
