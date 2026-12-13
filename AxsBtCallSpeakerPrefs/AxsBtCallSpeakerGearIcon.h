#pragma once

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 仿系统蓝牙设备行右侧的“设置”小图标：波浪花瓣外轮廓 + 内圆环（参考用户提供的线稿）。
/// 用 CoreGraphics 矢量绘制，颜色默认系统蓝（与系统蓝牙 ⓘ 同色 #007AFF）。
@interface AxsBtCallSpeakerGearIcon : NSObject

/// 生成指定尺寸、颜色、线宽的图标（透明底，可直接放进 UIImageView / UIButton）。
+ (UIImage *)axs_gearImageWithSize:(CGFloat)size color:(UIColor *)color lineWidth:(CGFloat)lineWidth;

/// 便捷方法：系统蓝、标准线宽。
+ (UIImage *)axs_gearImageWithSize:(CGFloat)size;

@end

NS_ASSUME_NONNULL_END
