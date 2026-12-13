#import "AxsBtCallSpeakerDeviceRowCell.h"
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>

@interface AxsBtCallSpeakerDeviceRowCell ()
@property (nonatomic, strong) UILabel *axs_nameLabel;
@property (nonatomic, strong) UILabel *axs_statusLabel;
@property (nonatomic, strong) UIButton *axs_infoButton;
@end

@implementation AxsBtCallSpeakerDeviceRowCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style
              reuseIdentifier:(NSString *)reuseIdentifier
                     specifier:(PSSpecifier *)specifier {
    self = [super initWithStyle:UITableViewCellStyleDefault
               reuseIdentifier:reuseIdentifier
                    specifier:specifier];
    if (self) {
        // 整行可点（由控制器重写 didSelectRowAtIndexPath 接管）；ⓘ 按钮单独消费点击。
        self.selectionStyle = UITableViewCellSelectionStyleDefault;
        // 不手动设置 cell/contentView 背景：交给 PSTableCell + 系统卡片背景管理，
        // 与真机验证稳定的 YinCamera 自定义 cell 一致，避免 clearColor 把白色卡片背景弄透明。

        // 关键：隐藏 PSTableCell 自带标题 label（textLabel / titleTextLabel / titleLabel），
        // 改用完全自控的 axs_nameLabel。避免 PS 在 refresh 时覆盖字体，或 modern layout
        // 下双标题 label 重叠造成“字偏大/发粗”。
        [self axs_hideSystemTitleLabels];

        // 设备名：固定 17pt regular（按真机系统蓝牙截图量得，与原生一致）。
        _axs_nameLabel = [[UILabel alloc] init];
        _axs_nameLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightRegular];
        _axs_nameLabel.textColor = [UIColor labelColor];
        _axs_nameLabel.numberOfLines = 1;
        _axs_nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        _axs_nameLabel.backgroundColor = [UIColor clearColor];
        [self.contentView addSubview:_axs_nameLabel];

        // 状态：15pt 原生灰（对应系统蓝牙“未连接”的字号/颜色）。
        _axs_statusLabel = [[UILabel alloc] init];
        _axs_statusLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightRegular];
        _axs_statusLabel.textColor = [UIColor secondaryLabelColor];
        _axs_statusLabel.textAlignment = NSTextAlignmentRight;
        _axs_statusLabel.numberOfLines = 1;
        _axs_statusLabel.backgroundColor = [UIColor clearColor];
        [self.contentView addSubview:_axs_statusLabel];

        // ⓘ：系统蓝牙原生即蓝色 #007AFF；视觉直径 22pt，点击热区保持 36pt。
        _axs_infoButton = [UIButton buttonWithType:UIButtonTypeSystem];
        UIImage *infoImg = nil;
        if ([UIImage respondsToSelector:@selector(systemImageNamed:)]) {
            infoImg = [UIImage systemImageNamed:@"info.circle"];
        }
        if (!infoImg) {
            // 兜底：用系统内置 info 图标（iOS 17 实际走 SF Symbol，此分支仅为防御）。
            infoImg = [UIImage imageNamed:@"info"];
        }
        [_axs_infoButton setImage:infoImg forState:UIControlStateNormal];
        _axs_infoButton.tintColor = [UIColor systemBlueColor];
        _axs_infoButton.contentMode = UIViewContentModeScaleAspectFit;
        _axs_infoButton.frame = CGRectMake(0, 0, 36, 36);
        [_axs_infoButton addTarget:self
                             action:@selector(axs_infoTapped)
                   forControlEvents:UIControlEventTouchUpInside];
        [self.contentView addSubview:_axs_infoButton];

        [self axs_refreshFromSpecifier:specifier];
    }
    return self;
}

/// 隐藏 PSTableCell 可能使用的全部系统标题 label（运行时安全访问，不依赖私有头）。
- (void)axs_hideSystemTitleLabels {
    self.textLabel.hidden = YES;
    // PSTableCell modern layout 可能使用 titleTextLabel / titleLabel。
    // 用 KVC 读取（@try 兜底），避免 performSelector 在 ARC 下的泄漏告警被 CI 当作错误。
    for (NSString *key in @[@"titleTextLabel", @"titleLabel"]) {
        @try {
            id obj = [self valueForKey:key];
            if ([obj isKindOfClass:[UILabel class]]) {
                ((UILabel *)obj).hidden = YES;
            }
        } @catch (__unused NSException *e) {}
    }
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    // super 可能重新显示/配置系统标题 label，每次刷新都再次隐藏，确保只有自控 label 可见。
    [self axs_hideSystemTitleLabels];
    [self axs_refreshFromSpecifier:specifier];
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.onInfoTapped = nil;
    [self axs_hideSystemTitleLabels];
}

- (void)axs_refreshFromSpecifier:(PSSpecifier *)specifier {
    if (![specifier isKindOfClass:[PSSpecifier class]]) return;

    NSString *name = [specifier propertyForKey:@"axs_name"];
    if ([name isKindOfClass:[NSString class]] && name.length) {
        self.axs_nameLabel.text = name;
    } else {
        self.axs_nameLabel.text = specifier.name ?: @"";
    }

    NSString *status = [specifier propertyForKey:@"axs_status"];
    self.axs_statusLabel.text = ([status isKindOfClass:[NSString class]] && status.length)
        ? status : @"未设置";
    [self.axs_statusLabel sizeToFit];
}

- (void)axs_infoTapped {
    if (self.onInfoTapped) {
        self.onInfoTapped();
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGFloat w = CGRectGetWidth(self.contentView.bounds);
    CGFloat h = CGRectGetHeight(self.contentView.bounds);
    if (w <= 0 || h <= 0) return;

    const CGFloat side = 16.0;        // 设备名距卡片左缘（iOS 标准 cell 内容边距）
    const CGFloat infoVisual = 22.0;  // 原生 ⓘ 视觉直径（真机截图实测约 21.5pt）
    const CGFloat infoHit = 36.0;     // 按钮点击热区
    const CGFloat infoRight = 14.0;   // 热区右缘距 contentView 右缘
    const CGFloat gap = 10.0;

    // ⓘ 热区固定最右并垂直居中；图标在热区内居中（UIButton 自动处理 imageView）。
    self.axs_infoButton.frame = CGRectMake(w - infoRight - infoHit,
                                           (h - infoHit) / 2.0,
                                           infoHit, infoHit);
    self.axs_infoButton.imageView.contentMode = UIViewContentModeScaleAspectFit;
    self.axs_infoButton.imageView.frame = CGRectMake((infoHit - infoVisual) / 2.0,
                                                     (infoHit - infoVisual) / 2.0,
                                                     infoVisual, infoVisual);

    // 状态文字在 ⓘ 热区左侧。
    CGFloat statusW = CGRectGetWidth(self.axs_statusLabel.bounds);
    CGFloat statusH = 20.0;
    CGFloat statusRight = infoRight + infoHit + gap;
    self.axs_statusLabel.frame = CGRectMake(w - statusRight - statusW,
                                           (h - statusH) / 2.0,
                                           statusW, statusH);

    // 设备名占据左侧到状态文字之间；自控 label 垂直铺满，文字默认垂直居中。
    CGFloat textX = side;
    CGFloat textW = w - textX - statusRight - statusW - gap;
    self.axs_nameLabel.frame = CGRectMake(textX, 0, MAX(textW, 40.0), h);
}

@end
