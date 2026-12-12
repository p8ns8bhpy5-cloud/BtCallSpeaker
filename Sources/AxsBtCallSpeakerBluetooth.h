#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 蓝牙设备信息（运行时从私有 BluetoothManager 动态读取，不链接私有框架）。
@interface AxsBtCallSpeakerBluetoothDevice : NSObject
@property (nonatomic, copy) NSString *address;   // 蓝牙 MAC 地址，作为配置匹配键
@property (nonatomic, copy) NSString *name;     // 设备名
@property (nonatomic, assign) BOOL connected;   // 当前是否已连接
@property (nonatomic, assign) BOOL paired;     // 是否已配对
@property (nonatomic, assign) BOOL audioDevice; // 是否为苹果音频设备（耳机/车载/音箱）
@end

/// 运行时动态访问系统私有 BluetoothManager（/System/Library/PrivateFrameworks/BluetoothManager.framework）。
/// 不使用 #import 私有头、不在 Makefile 链接该框架，避免 dylib 产生额外强链；
/// 所有调用都在后台串行队列 + @try 中完成，失败时上层回退到 AVAudioSession 路由检测。
@interface AxsBtCallSpeakerBluetooth : NSObject

/// BluetoothManager 私有类是否可用（已加载或可 dlopen）。
+ (BOOL)axs_isAvailable;

/// 当前已连接的蓝牙设备（connectedDevices），每项为 AxsBtCallSpeakerBluetoothDevice。
+ (NSArray<AxsBtCallSpeakerBluetoothDevice *> *)axs_connectedDevices;

/// 全部已配对设备（pairedDevices），供面板枚举。
+ (NSArray<AxsBtCallSpeakerBluetoothDevice *> *)axs_pairedDevices;

/// 在“当前已连接设备”中，找出地址命中 devicePolicies（address -> speaker/earpiece）的设备。
/// 返回命中的策略字符串（@"speaker" / @"earpiece"）；未命中返回 nil。
/// 多台同时命中时，优先返回音频设备，其次取第一台。
+ (nullable NSString *)axs_policyForConnectedDevicesWithPolicies:(NSDictionary<NSString *, NSString *> *)policies
                                                        matchedDevice:(NSString * _Nullable * _Nullable)matchedName;

@end

NS_ASSUME_NONNULL_END
