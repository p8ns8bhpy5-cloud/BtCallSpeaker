#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 通话音频路由控制器（TUCallCenter.routeController / TURouteController）的运行时封装。
///
/// 为什么需要它（v1.2.0 关键修复）：
/// 在 SpringBoard 等非通话 UI 进程里，AVAudioSession 的 overrideOutputAudioPort: 只改本进程
/// 自己的音频会话，对系统蜂窝通话无效（真机日志：调用返回成功，但 outputs 始终是
/// BluetoothHFP/Receiver，路由纹丝不动，UI 兜底在 SpringBoard 也找不到通话按钮）。
/// 而 TUCallCenter 持有的 TURouteController 通过 XPC 与 callservicesd 通信，
/// pickRoute: 会让系统真正切换通话音频路由（扬声器 / 听筒 / 蓝牙），这也是系统通话界面与
/// NiceCaller 等插件使用的同一通道；NiceCaller 主 dylib 注入 SpringBoard 时正是用
/// `TUCallCenter.sharedInstance.routeController.speakerRoute -> pickRoute:` 完成免提。
///
/// 本类全部通过 NSClassFromString + objc_msgSend 动态调用，不链接 TelephonyUtilities，
/// 符合 NathanLR + ElleKit 零强链约束。所有方法均做 nil 保护，可在任意被注入进程安全调用。
@interface AxsBtCallSpeakerCallRoute : NSObject

+ (instancetype)shared;

/// TUCallCenter 类与 sharedInstance 是否可用（框架已加载或可 dlopen）。
@property (nonatomic, readonly) BOOL tuAvailable;

/// TUCallCenter.routeController 是否非空（通话路由控制器通常在通话建立后才就绪）。
- (BOOL)routeControllerReady;

/// 当前是否存在音频/视频通话（currentAudioAndVideoCallCount > 0，兜底 currentCallCount）。
- (BOOL)hasActiveCall;

/// 切换到手机内置扬声器（免提）。
/// @param message 可选输出参数，返回本次操作的人类可读诊断（含路由列表/切换前后状态）。
/// @return 是否成功发起 pickRoute:（不代表系统已完成切换，需稍后用 isSpeakerPicked 验证）。
- (BOOL)pickSpeakerWithMessage:(NSString * _Nullable * _Nullable)message;

/// 切换到手机内置听筒。
- (BOOL)pickReceiverWithMessage:(NSString * _Nullable * _Nullable)message;

/// 强制发起 pickRoute:（即使 TU 报告当前已 picked 也再次调用）。
/// 通话建立初期系统会把路由回拉到蓝牙 HFP，需要在接通窗口内反复强制指定目标路由。
- (BOOL)forcePickSpeakerWithMessage:(NSString * _Nullable * _Nullable)message;
- (BOOL)forcePickReceiverWithMessage:(NSString * _Nullable * _Nullable)message;

/// 微信等第三方 CallKit 通话的 HFP 协商窗口更长、系统反复回拉蓝牙。
/// 与 forcePick 的区别：只要目标路由存在就每次都真正调用 pickRoute:，
/// 不做“当前已是目标则跳过”的短路（调用方已用 AVAudioSession 实际输出做去重）。
- (BOOL)alwaysPickSpeakerWithMessage:(NSString * _Nullable * _Nullable)message;
- (BOOL)alwaysPickReceiverWithMessage:(NSString * _Nullable * _Nullable)message;

/// 按路由 uniqueIdentifier 直接 pick（pickRouteWithUniqueIdentifier:），
/// 作为 pickRoute: 对象传参之外的更底层通道，返回是否成功发起。
- (BOOL)pickRouteWithUniqueIdentifier:(NSString *)uid message:(NSString * _Nullable * _Nullable)message;

/// 备用全局音频输出设备通道：TUAudioDeviceController.setCurrentAudioOutputDeviceToDeviceWithUID:
/// （XPC 到 callservicesd）。仅在 TURouteController 不可用时兜底，返回是否成功发起。
- (BOOL)setGlobalOutputDeviceToSpeaker:(BOOL)speaker message:(NSString * _Nullable * _Nullable)message;

/// 列出当前 TUCallCenter.currentCalls 的来源信息（provider bundleId/displayName/callUUID/connected），
/// 用于真机日志区分蜂窝电话与微信等第三方 CallKit 通话。
- (NSArray<NSString *> *)axs_callSourceDescriptions;

/// 当前 pickedRoute 是否为内置扬声器 / 听筒（仅作诊断；实际音频输出以 AVAudioSession 为准）。
- (BOOL)isSpeakerPicked;
- (BOOL)isReceiverPicked;

/// 当前路由控制器中所有“蓝牙”路由的名称（通话中用于实时校正设备连接状态）。
- (NSArray<NSString *> *)liveBluetoothRouteNames;

/// 路由控制器与全部可用路由的诊断描述（多行），供日志输出。
- (NSString *)diagnosticDescription;

@end

NS_ASSUME_NONNULL_END
