#pragma once

#import <Preferences/PSTableCell.h>

NS_ASSUME_NONNULL_BEGIN

/// 主页“我的设备”列表行（系统蓝牙风格）：
/// 左侧设备名（复用 PSTableCell 自带 textLabel），右侧灰色“未设置/已设置”，
/// 最右蓝色 ⓘ 按钮。点 ⓘ 或整行都由控制器弹出“启动 / 关闭”操作表。
///
/// 数据通过 specifier.properties 传入：
///   axs_mac    规范化 MAC（写入 devicePolicies 的键）
///   axs_name   展示名
///   axs_status 右侧状态文案（未设置 / 已设置）
@interface AxsBtCallSpeakerDeviceRowCell : PSTableCell

/// 点右侧 ⓘ 按钮时回调（控制器在 willDisplayCell 注入）。
@property (nonatomic, copy, nullable) void (^onInfoTapped)(void);

@end

NS_ASSUME_NONNULL_END
