// =============================================================================
//  AxsBtCallSpeakerMain.xm — 蓝牙通话免提 · 入口（rootless / NathanLR + ElleKit）
//
//  本文件只使用 Logos 的 %ctor，不使用 %hook：核心逻辑通过系统通知
//  （TUCallCenter 通话状态）、公开 CallKit CXCallObserver 与 AVAudioSession
//  路由 API 驱动，不需要 method swizzle，因此不引用 MSHookMessageEx、
//  不链接 CydiaSubstrate，可在仅有 libellekit 的电话进程正常注入。
//
//  延迟 1 秒启动，等电话进程的 TUCallCenter / AVAudioSession 就绪。
// =============================================================================

#import <UIKit/UIKit.h>
#import "AxsBtCallSpeakerManager.h"

%ctor {
    @autoreleasepool {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try {
                [AxsBtCallSpeakerManager axs_start];
            } @catch (__unused NSException *e) {}
        });
    }
}
