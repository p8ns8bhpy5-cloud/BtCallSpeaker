// =============================================================================
//  AxsBtCallSpeakerWXMain.xm — 微信前台通话免提入口（1.7.0 微信版）
//
//  仅注入 com.tencent.xin。本文件只用 %ctor 启动微信路由控制器，不使用 %hook、
//  不引用 CydiaSubstrate，可在仅有 libellekit 的 NathanLR + ElleKit 环境正常注入。
//
//  行为：微信通话中，若连接了设置页“已设置”的蓝牙设备，则强制手机扬声器免提；
//  贴耳回听筒、拿开回扬声器；通话结束恢复系统默认。同时把 AVAudioSession /
//  MPAVRoutingController / 微信 VoIP 私有类信息写入 BtCallSpeaker.log 供定位。
//  所有切换均为公开 AVAudioSession API + @try 保护，不替换微信任何 IMP。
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
