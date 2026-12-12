#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 蓝牙通话免提核心控制器（每个被注入进程各有一个单例，逻辑幂等，可多进程并存）。
///
/// 行为：当“面板中勾选的蓝牙设备”连接时，系统蜂窝电话接通后，按该设备配置的策略
/// 把通话音频强制切到手机扬声器（speaker 免提）或手机听筒（earpiece），并在接通后
/// 短时间内密集强制确认路由，对抗系统把音频拉回蓝牙。通话结束后恢复系统默认路由。
///
/// 全部通过系统通知 + 公开 API（AVAudioSession / CallKit）+ TU 路由动态调用 + 运行时 UI
/// 兜底实现，不 hook 任何私有方法、不链接 CydiaSubstrate，可在 NathanLR + ElleKit 下注入。
@interface AxsBtCallSpeakerManager : NSObject

/// 幂等启动（dispatch_once），由 Main.xm 的 %ctor 调用。
+ (void)axs_start;

/// 当前实际使用的日志文件路径（首个可写路径），供面板/诊断展示。
+ (nullable NSString *)axs_currentLogPath;

@end

NS_ASSUME_NONNULL_END
