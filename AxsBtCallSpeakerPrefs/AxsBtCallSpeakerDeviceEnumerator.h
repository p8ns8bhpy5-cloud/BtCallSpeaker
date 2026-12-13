#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 面板侧蓝牙设备信息（与 tweak 侧类名不同，避免同进程同名类冲突）。
@interface AxsBtCallSpeakerDeviceInfo : NSObject
@property (nonatomic, copy) NSString *address;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *defaultName;
@property (nonatomic, copy) NSString *deviceType;   // 原生设备类型中文（如“汽车音响/耳机/音箱”），取不到为“蓝牙设备”
@property (nonatomic, assign) BOOL connected;
@property (nonatomic, assign) BOOL paired;
@property (nonatomic, assign) BOOL audioDevice;
@property (nonatomic, copy) NSString *source;
@end

/// 在设置进程中枚举已配对/已连接蓝牙设备。
/// 多来源合并：①私有 BluetoothManager（paired/connected + 内部缓存字典）；
/// ②系统蓝牙历史 plist（com.apple.MobileBluetooth.devices.plist，主力）；
/// ③tweak 侧写入的 /var/mobile/Library/BtCallSpeaker.devices.plist 缓存（兜底）。
@interface AxsBtCallSpeakerDeviceEnumerator : NSObject

/// 合并所有来源，按地址去重，已连接优先，按名称排序。
+ (NSArray<AxsBtCallSpeakerDeviceInfo *> *)axs_enumerateDevices;

/// BluetoothManager 私有类是否可用。
+ (BOOL)axs_isAvailable;

/// 把最近一次枚举的诊断信息写入面板日志（供“查看运行日志”回传）。
+ (void)axs_writeDiagnosticLog;

@end

NS_ASSUME_NONNULL_END
