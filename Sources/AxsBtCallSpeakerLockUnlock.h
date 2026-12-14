#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 跨进程 Darwin 通知名（微信进程 <-> SpringBoard）。
/// 方向严格区分，避免 SB 自发自收造成回环：
///   WX -> SB : lock-video-incoming   微信视频来电（真邀请方法）
///   SB -> WX : lock-video-accept     SB 解锁后下发“执行自动接听”指令（SB 会重发直到收到回执）
///   WX -> SB : lock-video-answer-done 微信已成功点击接听（或观测到用户手动接听），SB 停止重发/收卡
///   SB -> WX : lock-unlock-result    SB 解锁结果（回传给微信，可选）
extern NSString *const AxsLockVideoIncomingNotification;
extern NSString *const AxsLockVideoAcceptNotification;
extern NSString *const AxsLockVideoAnswerDoneNotification;
extern NSString *const AxsLockUnlockResultNotification;

/// SpringBoard 锁屏微信视频来电：系统横幅 hook 主触发 + 多源锁屏状态机 + 点按自动解锁接听（1.7.0-42）。
///
/// 职责：
///  1. hook SBNotificationBannerDestination 的通知横幅入口，识别“微信视频通话”系统横幅（主触发，
///     先快照后无条件放行原 IMP，绝不阻断系统横幅）；WX Darwin incoming 作为兜底汇聚；
///  2. 多源融合判定锁屏（SBLockScreenManager 状态 + 密码 UI + SBCoverSheetWindow + 锁屏切换器
///     SBMainSwitcherWindow + Darwin），避免单一 isUILocked 在切换器/横幅过渡态瞬时误判；
///  3. 锁屏弹插件卡片，用户点“接听”后用设置页绑定密码调用系统私有解锁 API；
///  4. 解锁成功后拉起微信并周期重发 accept 指令，直到收到 WX 的 answer-done 回执；
///  5. 全程只做观察与“用户点击接听后”的解锁，绝不阻断系统/微信原行为。
///
/// 安全：密码只从加密偏好读取到内存，日志中只出现“已设置/未设置/长度/成功失败/密钥指纹”，绝不打印明文。
@interface AxsBtCallSpeakerLockUnlock : NSObject

+ (instancetype)shared;

/// 由 Manager 在 SpringBoard 进程启动时调用（幂等）。
- (void)axs_startInSpringBoard;

/// 当前是否处于锁屏（多源稳健判定；非主线程仅做 SBLockScreenManager 简单查询兜底）。
- (BOOL)axs_isLocked;

/// 用已存储密码尝试解锁。reason 仅用于日志（如“微信接听”）。
/// 返回：1=解锁成功/已解锁；0=调用了但失败；-1=未配置密码/API 不可用/未锁屏。
- (NSInteger)axs_attemptUnlockWithReason:(NSString *)reason;

/// dump 当前 keyWindow 视图层级到主日志（诊断锁屏来电 UI 形态）。
- (void)axs_dumpLockScreenHierarchyWithTag:(NSString *)tag;

@end

NS_ASSUME_NONNULL_END
