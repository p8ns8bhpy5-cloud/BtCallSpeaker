#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 面板侧蓝牙设备信息（与 tweak 侧类名不同，避免同进程同名类冲突）。
@interface AxsBtCallSpeakerDeviceInfo : NSObject
@property (nonatomic, copy) NSString *address;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, assign) BOOL connected;
@property (nonatomic, assign) BOOL paired;
@property (nonatomic, assign) BOOL audioDevice;
@end

/// 在设置进程中运行时枚举已配对/已连接蓝牙设备（动态调用私有 BluetoothManager）。
@interface AxsBtCallSpeakerDeviceEnumerator : NSObject

/// 合并 pairedDevices 与 connectedDevices，按地址去重，已连接优先，按名称排序。
+ (NSArray<AxsBtCallSpeakerDeviceInfo *> *)axs_enumerateDevices;

/// BluetoothManager 私有类是否可用。
+ (BOOL)axs_isAvailable;

@end

NS_ASSUME_NONNULL_END
