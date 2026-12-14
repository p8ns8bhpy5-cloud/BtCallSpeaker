#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 跨进程 Darwin 通知名（微信进程 <-> SpringBoard）。
/// 微信侧检测到“视频来电”或“用户点了接听”时 post；SB 侧监听并驱动解锁/诊断。
extern NSString *const AxsLockVideoIncomingNotification; // 微信视频来电（锁屏/后台）
extern NSString *const AxsLockVideoAcceptNotification;     // 用户在微信来电界面点了接听
extern NSString *const AxsLockUnlockResultNotification;    // SB 解锁结果（回传给微信，可选）

/// SpringBoard 锁屏视频来电：诊断 + 自动解锁（1.7.0-40 探针版）。
///
/// 职责：
///  1. 启动时枚举 SBLockScreenManager 的解锁/锁屏相关方法，确认真机 iOS17.0 签名；
///  2. 监听 com.apple.springboard.lockstate，维护“是否锁屏”状态；
///  3. 收到微信“接听”信号且处于锁屏时，用设置页绑定的密码调用系统私有解锁 API；
///  4. 锁屏/来电时 dump 前台窗口与视图层级，用于判断来电界面是微信自绘还是系统通知；
///  5. 全程只做观察与“用户点击接听后”的解锁，绝不阻断系统/微信原行为。
///
/// 安全：密码只从加密偏好读取到内存，日志中只出现“已设置/未设置/长度/成功失败”，绝不打印明文。
@interface AxsBtCallSpeakerLockUnlock : NSObject

+ (instancetype)shared;

/// 由 Manager 在 SpringBoard 进程启动时调用（幂等）。
- (void)axs_startInSpringBoard;

/// 当前是否处于锁屏（SBLockScreenManager.isUILocked，失败回退 Darwin 状态）。
- (BOOL)axs_isLocked;

/// 用已存储密码尝试解锁。reason 仅用于日志（如“微信接听”）。
/// 返回：1=解锁成功/已解锁；0=调用了但失败；-1=未配置密码/API 不可用/未锁屏。
- (NSInteger)axs_attemptUnlockWithReason:(NSString *)reason;

/// dump 当前 keyWindow 视图层级到主日志（诊断锁屏来电 UI 形态）。
- (void)axs_dumpLockScreenHierarchyWithTag:(NSString *)tag;

@end

NS_ASSUME_NONNULL_END
