#pragma once

#import <UIKit/UIKit.h>

@class AxsBtCallSpeakerDeviceInfo;

NS_ASSUME_NONNULL_BEGIN

/// 单台蓝牙设备的通话方式详情页（仿系统蓝牙设备详情）：
/// 顶部显示设备名；“设备类型”只读展示系统识别类型；下方三个单选项：
/// 免提 / 听筒 / 免提贴耳听筒。
@interface AxsBtCallSpeakerDeviceDetailController : UITableViewController

- (instancetype)initWithDevice:(AxsBtCallSpeakerDeviceInfo *)device
                        policy:(nullable NSString *)policy
                     onChanged:(nullable void (^)(NSString * _Nullable policy))onChanged;

@end

NS_ASSUME_NONNULL_END
