#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 蓝牙通话免提核心控制器。
///
/// 行为：仅当检测到蓝牙音频设备（HFP/A2DP/LE）连接时，在系统蜂窝电话
/// 接通的瞬间，把通话音频强制切到手机扬声器（免提），并在接通后短时间内
/// 多次确认路由，对抗系统把音频拉回蓝牙。通话结束后恢复系统默认路由。
///
/// 全部通过系统通知 + 公开 API（AVAudioSession / CallKit）+ 运行时 UI
/// 兜底实现，不 hook 任何私有方法，可在 NathanLR + ElleKit 下稳定注入。
@interface AxsBtCallSpeakerManager : NSObject

/// 幂等启动（dispatch_once），由 Main.xm 的 %ctor 延迟调用。
+ (void)axs_start;

@end

NS_ASSUME_NONNULL_END
