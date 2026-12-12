// =============================================================================
//  AxsBtCallSpeakerMain.xm — 蓝牙通话免提 · 入口（rootless / NathanLR + ElleKit）
//
//  本文件只使用 Logos 的 %ctor，不使用 %hook：核心逻辑通过系统通知
//  （TUCallCenter 通话状态）、公开 CallKit CXCallObserver、AVAudioSession 路由
//  与 TUCallCenter.routeController.pickRoute 动态调用驱动，不需要 method swizzle，
//  因此不引用 MSHookMessageEx、不链接 CydiaSubstrate，可在仅有 libellekit 的
//  电话 / InCallService / SpringBoard 进程正常注入。
//
//  ctor 内先同步触发一次“加载即写日志”，再延迟 0.5 秒启动完整监听，
//  以便在真机上仅凭日志文件就能确认 dylib 是否注入成功。
// =============================================================================

#import <UIKit/UIKit.h>
#import "AxsBtCallSpeakerManager.h"

%ctor {
    @autoreleasepool {
        // 立即启动：Manager 内部会第一时间写“已加载”诊断日志（不依赖配置/通知）。
        @try {
            [AxsBtCallSpeakerManager axs_start];
        } @catch (__unused NSException *e) {}
    }
}
