#pragma once

#import <Preferences/PSTableCell.h>

NS_ASSUME_NONNULL_BEGIN

/// 主页“我的设备”列表行（系统蓝牙风格）：
/// 左侧设备名（自控 UILabel，固定 17pt，避免 PSTableCell 字体被覆盖/重影偏大），
/// 右侧灰色“未设置/已设置”（15pt），最右蓝色 ⓘ 按钮（视觉 22pt，热区 36pt）。
/// 点 ⓘ 或整行都由控制器弹出“启动 / 关闭”操作表。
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
