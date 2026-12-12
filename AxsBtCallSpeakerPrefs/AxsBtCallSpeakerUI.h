#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 面板三页共享的视觉 / 交互工具：主题色、设备分类图标、胶囊标签、状态点、卡片、Toast、触感、插件图标。
/// 全部使用系统公开 API（UIKit / SF Symbols），自动适配浅色 / 深色模式。
@interface AxsBtCallSpeakerUI : NSObject

/// 主题蓝（系统动态色）。
+ (UIColor *)axs_themeColor;

/// 根据设备名推断 SF Symbol 图标名（运行时不可用会回退 bluetooth）。
+ (NSString *)axs_symbolNameForDeviceName:(nullable NSString *)name;

/// 根据设备名推断分类主题色。
+ (UIColor *)axs_tintColorForDeviceName:(nullable NSString *)name;

/// 设备分类中文短标签（耳机 / 影音 / 手柄 / 穿戴 / 手机 / 车载 / 键盘 / 鼠标 / 蓝牙设备）。
+ (NSString *)axs_categoryNameForDeviceName:(nullable NSString *)name;

/// 设备类型图标视图：size 边长的圆角浅色底 + 分类 SF Symbol。
+ (UIImageView *)axs_deviceIconViewForName:(nullable NSString *)name size:(CGFloat)size;

/// 胶囊标签（带内边距、全圆角、背景色、文字色），sizeToFit 后即可使用。
+ (UILabel *)axs_pillWithText:(NSString *)text bgColor:(UIColor *)bg fgColor:(UIColor *)fg;

/// 连接状态圆点（绿色=已连接，灰色=未连接）。
+ (UIView *)axs_statusDotConnected:(BOOL)connected;

/// 卡片容器（圆角 16，次级分组背景色，自动适配深色）。
+ (UIView *)axs_cardView;

/// 在 keyWindow 上显示轻提示，约 1.6s 自动消失（不打断操作）。
+ (void)axs_showToast:(NSString *)text;

/// 触感反馈。
+ (void)axs_hapticSelection;
+ (void)axs_hapticLight;
+ (void)axs_hapticSuccess;
+ (void)axs_hapticWarning;

/// 插件设置图标（从 PreferenceBundle 加载，自动取 @2x / @3x）。
+ (nullable UIImage *)axs_pluginIcon;

@end

NS_ASSUME_NONNULL_END
